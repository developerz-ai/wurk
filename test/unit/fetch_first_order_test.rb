# frozen_string_literal: true

require_relative '../test_helper'

# fetch_first.lua steps over runs of empty queues. Which queue a job comes from,
# and where the job then sits, must be what trying every queue in order gives:
# each case drains two copies of the same random queues, one through the script
# and one through the plain walk below, and compares every claim and every list.
class FetchFirstOrderTest < Wurk::Test::UnitCase
  parallelize_me!

  WALK = <<~LUA
    for i = 1, #KEYS, 2 do
      local job = redis.call('LMOVE', KEYS[i], KEYS[i + 1], 'RIGHT', 'LEFT')
      if job then return { (i + 1) / 2, job } end
    end
    return nil
  LUA

  # Queues 2..n reach the script, so these put 1, 15, 16, 17, 32, 33 and 50 there.
  SIZES = [2, 16, 17, 18, 33, 34, 51].freeze
  STEPS = 40

  def setup
    super
    @random = Random.new(Minitest.seed)
  end

  %i[strict weighted].each do |mode|
    define_method(:"test_#{mode}_order_claims_what_a_plain_walk_claims") do
      claims = SIZES.sum { |size| compare(size, mode) }

      assert_operator claims, :>, SIZES.size * 5, 'the queues were mostly empty, so little was compared'
    end
  end

  private

  # How many of the steps claimed a job.
  def compare(size, mode)
    fetcher, queues = fetcher_on(size, mode)
    fill(queues)
    claimed = Array.new(STEPS) do |step|
      order = fetcher.queues_cmd
      pair = [by_walk(order), by_script(fetcher, order)]

      assert_equal(*pair.map(&:to_a), "#{size} #{mode} queues, step #{step}, seed #{Minitest.seed}")
      push(queues.sample(random: @random), 1) if @random.rand(4).zero?
      pair.first
    end
    keys = queues + privates(queues)

    assert_equal lists(keys.map { |key| copy(key) }), lists(keys)
    claimed.count(&:itself)
  end

  # Paused queues are dropped before the script sees the order.
  def fetcher_on(size, mode)
    names = Array.new(size) { |i| "ffo-#{Process.pid}-#{object_id}-#{mode}-#{size}-#{i}" }
    config = Wurk::Configuration.new
    config.logger = Logger.new(IO::NULL)
    config.redis = { url: Wurk::Test.redis_url }
    config.queues = mode == :weighted ? names.map { |name| [name, @random.rand(1..5)] } : names
    config.default_capsule.prepare!
    names.sample(size / 10, random: @random).each { |name| Wurk::Queue.new(name).pause! }
    [config.default_capsule.fetcher, names.map { |name| Wurk::Keys.queue(name) }]
  end

  # A few busy queues among many empty ones, one of them always the last.
  def fill(queues)
    (queues.sample((queues.size / 8) + 1, random: @random) | [queues.last]).each do |queue|
      push(queue, @random.rand(1..3))
    end
  end

  def push(queue, count)
    count.times do
      job = @random.hex(6)
      [queue, copy(queue)].each { |key| redis('LPUSH', key, job) }
    end
  end

  def by_script(fetcher, order)
    index, job = Wurk.redis do |c|
      Wurk::Lua::Loader.eval_cached(c, :fetch_first, keys: fetcher.send(:claim_keys, order), argv: [])
    end
    [order[index], job] if job
  end

  def by_walk(order)
    keys = order.drop(1).flat_map { |queue| [copy(queue), copy(privates([queue]).first)] }
    index, job = redis('EVAL', WALK, keys.size, *keys)
    [order[index], job] if job
  end

  def privates(queues) = queues.map { |queue| Wurk::Fetcher::Reliable.private_queue_name(queue) }
  def copy(key) = "walk:#{key}"
  def lists(keys) = keys.map { |key| redis('LRANGE', key, 0, -1) }
  def redis(*) = Wurk.redis { |c| c.call(*) }
end
