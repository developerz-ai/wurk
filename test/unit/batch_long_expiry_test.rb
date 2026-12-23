# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/inline_worker'
require_relative '../support/batch_events'

# `expires_in` says how long the batch lives, and a batch is more than its hash.
# A set that expires first changes what the batch believes: without `-pkids` a
# parent fires while its child still runs, without `-died` it forgets a death.
class BatchLongExpiryTest < Wurk::Test::UnitCase
  include Wurk::Test::InlineWorker
  include Wurk::Test::BatchEvents

  NINETY_DAYS = 90 * 86_400

  class Quiet
    include Wurk::Job

    def perform(*); end
  end

  class Dying
    include Wurk::Job

    sidekiq_options retry: false

    def perform(*) = raise('dies')
  end

  class Failing
    include Wurk::Job

    def perform(*) = raise('fails')
  end

  def setup
    super
    @queue = "expiry-#{Process.pid}-#{object_id}"
    start_worker(@queue)
  end

  def test_every_set_of_a_long_lived_batch_lives_as_long_as_the_batch
    batch = recorded_batch(@queue, expires_in: NINETY_DAYS) do
      [Dying, Failing].each { |klass| klass.set(queue: @queue).perform_async }
      Quiet.set(queue: @queue).perform_in(3600)
      recorded_batch(@queue) { Quiet.set(queue: @queue).perform_in(3600) }
    end
    drain
    batch_ttl = ttl(batch, nil)

    assert_in_delta NINETY_DAYS, batch_ttl, 60
    short_lived = %w[jids failed died kids pkids].select { |set| ttl(batch, set) < batch_ttl - 60 }

    assert_empty short_lived, 'sets that expire before their batch'
  end

  # The live set goes when its last member does, and is born again with the next one:
  # a `jobs` block opened on the batch, or a job scheduled into it.
  def test_a_live_set_born_again_lives_as_long_as_the_batch
    batch = recorded_batch(@queue, expires_in: NINETY_DAYS) do
      Failing.set(queue: @queue).perform_async
      Quiet.set(queue: @queue).perform_async
    end
    redis('DEL', "b-#{batch.bid}-jids")
    in_a_block = nil
    Wurk::Batch.new(batch.bid).jobs { in_a_block = ttl(batch, 'jids') }
    redis('DEL', "b-#{batch.bid}-jids")
    Sidekiq::Client.push('class' => Quiet, 'args' => [], 'queue' => @queue, 'bid' => batch.bid,
                         'at' => Time.now.to_f + 3600)

    assert_in_delta NINETY_DAYS, in_a_block, 60, 'born with the hold of a block'
    assert_in_delta NINETY_DAYS, ttl(batch, 'jids'), 60, 'born with a scheduled job'
  end

  # The other direction: a short-lived batch keeps nothing past the default.
  def test_a_default_batch_keeps_the_default_clock
    batch = recorded_batch(@queue) do
      Dying.set(queue: @queue).perform_async
      Quiet.set(queue: @queue).perform_in(3600)
    end
    drain

    %w[jids died].each { |set| assert_in_delta Wurk::Batch::DEFAULT_EXPIRY_SECONDS, ttl(batch, set), 60 }
  end

  private

  def ttl(batch, set) = redis('TTL', ["b-#{batch.bid}", set].compact.join('-'))
end
