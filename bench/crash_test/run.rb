# frozen_string_literal: true

# Pushes SEATS jobs at once, kills the worker that has them KILLS times and writes
# /out/run.json. run.sh starts it in a container; docs/crash-test.md explains it.

require 'json'
require 'net/http'
require './app'

SEATS = Integer(ENV.fetch('SEATS'))
WORKERS = Integer(ENV.fetch('WORKERS'))
KILLS = Integer(ENV.fetch('KILLS'))
FIRST = Float(ENV.fetch('FIRST'))
EVERY = Float(ENV.fetch('EVERY'))

def now = (Time.now.to_f * 1000).round
def redis(*args) = Sidekiq.redis { |c| c.call(*args) }
def waiting = redis('LLEN', 'queue:default')
def mailbox(path) = JSON.parse(Net::HTTP.get(URI("http://mailbox:8025/api/v1/#{path}")))

# Polls until the block is true. Stops the run when the swarm is gone or `seconds` are over.
def wait_until(swarm, what, seconds:, every:)
  deadline = Time.now + seconds
  until yield
    abort "the swarm exited before #{what}, see swarm.log" if Process.wait(swarm, Process::WNOHANG)
    abort "gave up after #{seconds} s waiting for #{what}, see swarm.log" if Time.now > deadline
    sleep every
  end
end

def born(pid)
  File.stat("/proc/#{pid}").ctime
rescue SystemCallError
  Time.now
end

# The worker that holds jobs right now and has been alive the longest.
def oldest_busy(swarm)
  lists = redis('SCAN', 0, 'MATCH', 'queue:default|*', 'COUNT', 1000).last
  holds = lists.to_h { |key| [key.split('|')[2].to_i, key] }
  pid = `pgrep -P #{swarm}`.split.map(&:to_i).sort_by { |child| born(child) }.find { |child| holds[child] }
  [pid, holds[pid]] if pid
end

def crash(swarm, why)
  pid, list = oldest_busy(swarm)
  return unless pid

  Process.kill(:KILL, pid)
  at = now
  held = redis('LRANGE', list, 0, -1).map { |job| JSON.parse(job)['args'][0] }
  { at:, pid:, why:, list:, held: held.sort }
end

swarm = Process.spawn({ 'WURK_COUNT' => WORKERS.to_s }, 'bundle exec wurkswarm -r ./app.rb',
                      out: '/out/swarm.log', err: '/out/swarm.log')
wait_until(swarm, "#{WORKERS} workers", seconds: 60, every: 0.2) { Sidekiq::ProcessSet.new.size == WORKERS }
sleep 3

sold = now
TicketMail.perform_bulk((1..SEATS).map { |seat| [seat] })
queued = now
kills = []
[KILLS - 1, 0].max.times do |i|
  wait = (sold / 1000.0) + FIRST + (i * EVERY) - Time.now.to_f
  sleep wait if wait.positive?
  kill = nil
  wait_until(swarm, 'a busy worker', seconds: 60, every: 0.001) do
    waiting.zero? || (kill = crash(swarm, 'clock'))
  end
  break unless kill

  kills << kill
end
wait_until(swarm, 'an empty queue', seconds: 600, every: 0.001) { waiting.zero? }
kills << crash(swarm, 'last tickets') if KILLS.positive?
kills.compact!

deadline = Time.now + 30
sleep 0.1 until (waiting.zero? && redis('KEYS', 'queue:default|*').empty?) || Time.now > deadline
sleep 1
total = mailbox('messages?limit=1')['total']
mails = (0..(total / 500)).flat_map { |i| mailbox("messages?limit=500&start=#{i * 500}")['messages'] }
mails = mails.map { |m| [(Time.parse(m['Created']).to_f * 1000).round - sold, m['Subject'][/\d+/].to_i] }.sort
jobs = File.readlines('/out/jobs.log').map do |line|
  at, pid, what, seat = line.split
  [at.to_i - sold, pid.to_i, what, seat.to_i]
end
result = {
  wurk: Wurk::VERSION, ruby: RUBY_VERSION, redis: redis('INFO', 'server')[/redis_version:(\S+)/, 1],
  seats: SEATS, workers: WORKERS, queued: queued - sold,
  kills: kills.map { |k| k.merge(at: k[:at] - sold) }, mails:, jobs: jobs.sort,
  dead: Sidekiq::DeadSet.new.size, retries: Sidekiq::RetrySet.new.size
}
File.write('/out/run.json', JSON.generate(result))
Process.kill(:TERM, swarm)
Process.wait(swarm)
