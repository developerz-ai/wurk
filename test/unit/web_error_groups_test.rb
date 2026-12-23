# frozen_string_literal: true

require_relative '../test_helper'
require 'wurk/web/dashboard/error_groups'

# Wurk::Web::Dashboard::ErrorGroups: which failures count as one error. Two
# messages that differ only in an id, a number or an address are the same one;
# what tells two errors apart has to survive.
class WebErrorGroupsTest < Wurk::Test::UnitCase
  Groups = ::Wurk::Web::Dashboard::ErrorGroups

  SAME = {
    "Couldn't find User with 'id'=4821" => ["Couldn't find User with 'id'=77", "Couldn't find User with 'id'=N"],
    'No such customer: cus_NffrFeUfNV2Hib' => ['No such customer: cus_QqLmPzYtRwXaBc', 'No such customer: <id>'],
    'Rate limited (request req_8Hk2LmQ9)' => ['Rate limited (request req_0xF3Lm77)', 'Rate limited (request <id>)'],
    'order 3f2b8c1e-9d4a-4b6e-8f10-2a7c5d9e1b3f is locked' =>
      ['order 00000000-0000-4000-8000-0123456789AB is locked', 'order <id> is locked'],
    'missing blob 9e107d9d372bb6826bd81d3542a419d6' => ['missing blob e4d909c290d0fb1c', 'missing blob <id>'],
    'token V1StGXR8_Z5jdHi6B-myT expired' => ['token 3aBc9ZkQ2-pLw8Xv7_t0R expired', 'token <id> expired'],
    "undefined method 'x' for #<User:0x00007f3a1c0de8>" =>
      ["undefined method 'x' for #<User:0x000055d0aa>", "undefined method 'x' for #<User:<id>>"],
    'bounced: ana.lopez+a@example.com' => ['bounced: bo@mail.example.co.uk', 'bounced: <email>'],
    'Timeout::Error after 30.5s on 10.0.3.17:5432' => ['Timeout::Error after 7.25s on 10.12.0.4:6432',
                                                       'Timeout::Error after N.Ns on N.N.N.N:N'],
    'lost connection to ip-10-0-3-17.ec2.internal' => ['lost connection to ip-10-9-81-4.ec2.internal',
                                                       'lost connection to <id>.ecN.internal'],
    "boom 1\nfirst backtrace line" => ["boom 2\nanother line", 'boom N']
  }.freeze

  def test_messages_that_differ_only_in_an_id_share_a_group_whose_name_shows_none
    SAME.each do |one, (other, name)|
      first, second = [one, other].map { |message| fingerprint('E', message) }

      assert_equal name, first.message
      assert_equal first, second, one
    end
  end

  # Words an id mask must not eat, or unrelated errors would merge.
  def test_the_words_that_tell_errors_apart_survive
    ['undefined local variable or method user_identifier', 'SSL_ALERT_HANDSHAKE_FAILURE', 'column "created_at" is null',
     'uninitialized constant Billing::InvoiceMailerV', 'Net::OpenTimeout', 'deadbeef facade decade'].each do |message|
      assert_equal message, fingerprint('E', message).message
    end
    refute_equal fingerprint('A', 'same').id, fingerprint('B', 'same').id
    refute_equal fingerprint('A', 'one').id, fingerprint('A', 'two').id
  end

  def test_an_id_is_16_hex_digits_and_the_same_in_every_process
    assert_equal '3a6ef0b7a26ee7a5'.size, fingerprint('E', 'm').id.size
    assert_match(/\A\h{16}\z/, fingerprint('E', 'm').id)
    assert_equal Digest::SHA256.hexdigest("E\nm")[0, 16], fingerprint('E', 'm').id
  end

  def test_a_job_without_an_error_or_with_an_odd_one_still_has_a_group
    assert_equal ['', ''], [fingerprint(nil, nil).error_class, fingerprint(nil, nil).message]
    assert_equal '{"a" => N}'.delete(' '), fingerprint('E', { 'a' => 1 }).message.delete(' ')
    assert_equal "bad \uFFFD byte", fingerprint('E', "bad \xFF byte").message
    assert_equal 200, fingerprint('E', 'word ' * 5_000).message.size
  end

  def test_tallies_count_first_and_last_failure_and_the_job_classes
    groups = Groups::Tally.new
    groups.add(entry('A', 'failed_at' => 200, 'retried_at' => 900))
    groups.add(entry('B', 'failed_at' => 100))
    groups.add(entry('B', 'error_message' => 'other'))
    groups.add(entry('B', 'failed_at' => 300))

    first, second = groups.to_a

    assert_equal([3, 100.0, 900.0], first.values_at(:count, :first_at, :last_at))
    assert_equal [{ klass: 'B', count: 2 }, { klass: 'A', count: 1 }], first[:classes]
    assert_equal([1, nil, nil, 'other'], second.values_at(:count, :first_at, :last_at, :message))
    assert_equal 0, groups.folded
  end

  # The outage comes after a run of one-off errors: the cap picks by size, not
  # by who came first.
  def test_the_cap_keeps_the_largest_groups_whenever_they_turn_up
    groups = Groups::Tally.new(cap: 2)
    %w[one-off alpha other beta alpha beta beta].each { |text| groups.add(entry('A', 'error_message' => text)) }

    assert_equal([[['beta', 3], ['alpha', 2]], 2],
                 [groups.to_a.map { |group| group.values_at(:message, :count) }, groups.folded])
  end

  def test_a_job_with_an_unreadable_time_or_class_is_still_counted
    groups = Groups::Tally.new
    groups.add(entry({ 'odd' => 1 }, 'failed_at' => 'yesterday', 'retried_at' => [1]))
    groups.add(entry('A', 'failed_at' => 100))

    assert_equal([[2, 100.0, 100.0]], groups.to_a.map { |group| group.values_at(:count, :first_at, :last_at) })
  end

  private

  def fingerprint(error_class, message) = Groups::Fingerprints.new.of(error_class, message)

  def entry(klass, extra)
    Wurk::SortedEntry.new(nil, 1.0, Wurk.dump_json({ 'class' => klass, 'args' => [], 'jid' => 'j',
                                                     'error_class' => 'E', 'error_message' => 'same' }.merge(extra)))
  end
end
