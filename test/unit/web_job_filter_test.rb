# frozen_string_literal: true

require_relative '../test_helper'
require 'wurk/web/dashboard/job_filter'

# Wurk::Web::Dashboard::JobFilter: which jobs a listing's `?substr=` keeps. The
# raw payload is looked at first, so a miss costs no JSON parse; what that must
# never do is drop a row whose shown text matches.
class WebJobFilterTest < Wurk::Test::UnitCase
  Filter = ::Wurk::Web::Dashboard::JobFilter

  def test_matches_every_field_a_row_shows_whatever_the_case
    raw = payload('class' => 'SyncJob', 'args' => [42, 'user-7@x.io'], 'jid' => 'abc123',
                  'error_class' => 'Net::ReadTimeout', 'error_message' => 'Timed Out')

    ['syncjob', 'ABC123', 'net::read', 'timed out', 'USER-7@X'].each do |needle|
      assert keeps?(needle, raw), "#{needle.inspect} should match"
    end
    refute keeps?('elsewhere', raw)
  end

  # `queue` is in the payload but not in what the filter covers.
  def test_a_hit_in_a_field_the_filter_does_not_cover_is_not_a_match
    refute keeps?('billing-q', payload('queue' => 'billing-q'))
    refute keeps?('created_at', payload)
  end

  def test_a_miss_never_parses_the_payload
    built = 0
    Filter::Substring.new('nowhere').pick(payload) { built += 1 }

    assert_equal 0, built
  end

  # Text a row shows that its payload spells differently. Each of these is a
  # row the raw check alone would have dropped.
  def test_keeps_rows_whose_payload_spells_the_text_another_way
    escaped = '{"class":"J","args":["caf\u00e9 \u0041cme"],"jid":"j","error_message":"see http:\/\/x.io\/a"}'

    assert keeps?('café acme', escaped)
    assert keeps?('http://x.io/a', escaped)
    assert keeps?('1000.0', '{"class":"J","args":[1e3],"jid":"j"}')
    assert keeps?(',2]', '{"class":"J","args":[1, 2],"jid":"j"}')
    assert keeps?(':1', '{"class":"J","args":[{"a": 1}],"jid":"j"}')
  end

  # 20 payloads like this one took 20 s with a /…/i pattern, which starts over
  # at every character it almost matched.
  def test_a_needle_that_almost_matches_everywhere_stays_cheap
    raw = payload('args' => ['a' * 200_000])
    needle = "#{'a' * 499}b"
    started = ::Process.clock_gettime(::Process::CLOCK_THREAD_CPUTIME_ID)

    20.times { refute keeps?(needle, raw) }
    assert_operator ::Process.clock_gettime(::Process::CLOCK_THREAD_CPUTIME_ID) - started, :<, 2
  end

  def test_a_job_with_an_odd_class_is_still_matched_on_the_rest
    raw = payload('class' => 'ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper', 'args' => 5, 'jid' => 'odd-one')

    assert keeps?('odd-one', raw)
  end

  def test_keeps_a_mailer_by_the_name_it_is_shown_under
    raw = payload('class' => 'ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper',
                  'wrapped' => 'ActionMailer::MailDeliveryJob',
                  'args' => [{ 'job_class' => 'ActionMailer::MailDeliveryJob',
                               'arguments' => ['UserMailer', 'welcome', 'deliver_now', { 'args' => [1] }] }])

    assert keeps?('usermailer#welcome', raw)
    assert keeps?('null', raw), 'absent params are shown as null'
  end

  def test_finds_an_encrypted_job_by_its_mask_and_not_by_its_flag
    raw = payload('encrypt' => true, 'args' => %w[user-1 c2VjcmV0])

    assert keeps?('encrypted data', raw)
    refute keeps?('c2vjcmv0', raw), 'the ciphertext is not shown, so it is not matched'
  end

  # Otherwise typing a guess and seeing the row would confirm a hidden value.
  def test_a_redacted_argument_cannot_be_found_but_what_replaced_it_can
    with_redactor(->(job) { [job['args'].first, '[FILTERED]'] }) do
      raw = payload('args' => %w[user-1 s3cret])

      refute keeps?('s3cret', raw)
      assert keeps?('filtered', raw)
      assert keeps?('user-1', raw)
    end
  end

  def test_a_payload_that_is_not_a_job_or_not_utf8_does_not_raise
    assert keeps?('garbage', 'garbage{')
    refute keeps?('x', '[1,2]')
    refute keeps?('zzz', "{\"class\":\"\xFF\"}")
  end

  # The raw check against the full one, over payloads and needles made of the
  # characters that could tell them apart.
  def test_agrees_with_matching_the_shown_text_for_random_needles
    rng = Random.new(42)
    alphabet = ['a', 'E', '1', '0', '.', '-', ':', '/', ' ', ',', '#', '[', '"', 'é', 'n', 'u', 'l']
    word = ->(max) { Array.new(rng.rand(1..max)) { alphabet.sample(random: rng) }.join }

    2_000.times do
      raw = JSON.generate({ 'class' => word.call(6), 'jid' => word.call(4), 'error_message' => word.call(12),
                            'args' => [word.call(8), rng.rand(1000), rng.rand.round(3), { word.call(3) => nil }] },
                          ascii_only: rng.rand(4).zero?)
      needle = word.call(3)

      assert_equal shown(raw).include?(needle.downcase), keeps?(needle, raw), "needle #{needle.inspect} in #{raw}"
    end
  end

  private

  def payload(extra = {})
    JSON.generate({ 'class' => 'SomeJob', 'args' => [], 'jid' => 'f' * 24, 'queue' => 'default',
                    'created_at' => 1 }.merge(extra))
  end

  def keeps?(needle, raw)
    !Filter::Substring.new(needle).pick(raw) { Wurk::SortedEntry.new(nil, 1.0, raw) }.nil?
  end

  # Every field the filter covers, joined so that no needle spans two of them.
  def shown(raw)
    entry = Wurk::SortedEntry.new(nil, 1.0, raw)
    [entry.display_class, entry.jid, entry['error_class'], entry['error_message'],
     Wurk.dump_json(entry.display_args)].join("\n").downcase
  end

  def with_redactor(hook)
    original = ::Wurk.configuration.instance_variable_get(:@options)
    ::Wurk.configuration.instance_variable_set(:@options, original.merge(redact_args: hook))
    yield
  ensure
    ::Wurk.configuration.instance_variable_set(:@options, original)
  end
end
