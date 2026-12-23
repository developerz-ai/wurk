# frozen_string_literal: true

require_relative '../test_helper'
require 'wurk/web/dashboard/job_scan'

# Wurk::Web::ScanBudget: how much of a job set one request reads, in entries and
# in bytes, and a JobScan that stops there and says where to carry on.
class WebScanBudgetTest < Wurk::Test::UnitCase
  Budget = ::Wurk::Web::ScanBudget
  Scan = ::Wurk::Web::Dashboard::JobScan

  def test_a_scan_stops_at_its_bytes_and_carries_on_from_there
    rows = Array.new(5_000) { |i| ['x' * 1_000, i] }
    first, requests = scan(rows, 0, bytes: 2_000_000)

    assert_equal 2_000, first.scanned
    assert_equal 2_000, first.next_offset
    assert_equal [25, 100, 262], requests.first(3), 'a small page first, then as many as fill one'
    assert_operator requests.max, :<=, Budget::PAGE_BYTES / 1_000

    last, = scan(rows, 4_000, bytes: 2_000_000)

    assert_equal [1_000, nil], [last.scanned, last.next_offset]
  end

  def test_a_scan_stops_at_its_entries
    scan, requests = scan(Array.new(5_000) { |i| ['{}', i] }, 0, entries: 1_500)

    assert_equal [1_500, 1_500], [scan.scanned, scan.next_offset]
    assert_equal [25, 100, 400, 975], requests
  end

  # Small jobs say nothing about the ones below them: 100 above 600 of 400 KB
  # had one request read 240 MB.
  def test_a_scan_that_meets_large_entries_after_small_ones_stays_near_its_bytes
    rows = Array.new(100) { |i| ['x' * 200, i] } + Array.new(600, ['x' * 400_000, 0])
    fetched = 0
    scan, = scan(rows, 0) { |page| fetched += page.sum { |row, _| row.bytesize } }

    assert_operator fetched, :<, Budget::BYTES + 1_000_000
    assert_operator scan.next_offset, :<, 200
  end

  # One entry can be past the whole budget. It is read, or no request ever gets
  # past it.
  def test_an_entry_larger_than_the_budget_is_still_read
    scan, = scan([['x' * 500, 1], ['x', 2]], 0, bytes: 100)

    assert_operator scan.scanned, :>=, 1
  end

  private

  def scan(rows, from, **budget)
    requests = []
    scan = Scan.new(from, record: ->(*) {}, budget: Budget.new(**budget)) do |offset, count|
      requests << count
      page = rows[offset, count]
      yield page if block_given?
      [rows.size, page]
    end
    scan.each { |_row| nil }
    [scan, requests]
  end
end
