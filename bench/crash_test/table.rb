# frozen_string_literal: true

# Prints the table of docs/crash-test.md from run.json files:
#   ruby bench/crash_test/table.rb docs/benchmarks/2026-12-28/run-*.json
# Exits 1 when a ticket did not arrive or a held one was not finished by another worker.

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

# Whether another worker at least started the ticket after the crash.
def started_again?(run, seat, at, dead)
  run['jobs'].any? { |t, pid, what, s| s == seat && pid != dead && what == 'start' && t >= at }
end

# What is missing in a run, in words. Empty when every ticket arrived and was finished.
def gaps(run)
  open = held_tickets(run).zip(waits(run)).reject(&:last).map(&:first)
  started, untouched = open.partition { |ticket| started_again?(run, *ticket) }
  { 'did not arrive' => (1..run['seats']).to_a - run['mails'].map(&:last),
    'held, started again and not finished' => started.map(&:first),
    'held and never started again' => untouched.map(&:first) }.reject { |_, seats| seats.empty? }
end

# run-1.json is named by its file, run-1/run.json by its folder.
def label(path)
  name = File.basename(path, '.json')
  name == 'run' ? File.basename(File.dirname(File.expand_path(path))) : name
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
incomplete = false
ARGV.each do |path|
  run = JSON.parse(File.read(path))
  puts "| #{row(label(path), run).join(' | ')} |"
  gaps(run).each do |what, seats|
    incomplete = true
    warn "#{label(path)}: #{what}: #{seats.join(', ')}"
  end
end
exit 1 if incomplete
