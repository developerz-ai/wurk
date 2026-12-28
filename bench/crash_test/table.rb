# frozen_string_literal: true

# Prints the table of docs/crash-test.md from run.json files:
#   ruby bench/crash_test/table.rb docs/benchmarks/2026-12-28/run-*.json

require 'json'

def seconds(ms) = format('%.2f', ms / 1000.0)

def held_tickets(run)
  run['kills'].flat_map { |kill| kill['held'].map { |seat| [seat, kill['at'], kill['pid']] } }
end

# From the crash until another worker had sent the ticket, or had found it sent.
def waits(run)
  held_tickets(run).map do |seat, at, dead|
    done = run['jobs'].find { |t, pid, what, s| s == seat && pid != dead && what != 'start' && t >= at }
    done[0] - at if done
  end
end

def row(name, run)
  mails = run['mails'].group_by(&:last).transform_values { |list| list.map(&:first) }
  before = held_tickets(run).count { |seat, at, _| mails.fetch(seat, []).any? { |t| t <= at } }
  wait = waits(run).compact.sort
  middle = wait[wait.size / 2]
  [name, "#{mails.size} of #{run['seats']}", run['kills'].size, held_tickets(run).size, before,
   run['jobs'].count { |job| job[2] == 'skip' }, mails.count { |_, times| times.size > 1 },
   wait.empty? ? 'none' : [wait.first, middle, wait.last].map { |ms| seconds(ms) }.join(' / ')]
end

puts '| Run | Arrived | Crashes | Held by a crashed worker | Mail stamped before the crash | ' \
     'Found already sent | Arrived twice | Wait in s: shortest / middle / longest |'
puts "|#{'---|' * 8}"
ARGV.each do |path|
  run = JSON.parse(File.read(path))
  abort "#{path}: a held ticket was never picked up" if waits(run).any?(&:nil?)
  puts "| #{row(File.basename(path, '.json'), run).join(' | ')} |"
end
