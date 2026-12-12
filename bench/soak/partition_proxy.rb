# frozen_string_literal: true

require 'socket'

module WurkSoak
  # An owned loopback relay, not a firewall: only clients given #url are faulted.
  # Discarding RESP fragments requires closing affected streams when healing;
  # otherwise an old partial command could be applied after the partition ends.
  class PartitionProxy
    BUFFER_BYTES = 65_536
    MAX_CONNECTIONS = 256
    MAX_SECONDS = 90

    def initialize(upstream_port:, listen_port: 0)
      @listen_port = Integer(listen_port)
      raise ArgumentError, 'listen port must be valid' unless (0..65_535).cover?(@listen_port)

      @upstream_port = Integer(upstream_port)
      raise ArgumentError, 'upstream port must be valid' unless (1..65_535).cover?(@upstream_port)

      @lock = Mutex.new
      @changed = ConditionVariable.new
      @links = {}
      @pending = {}
      @faulted = {}
      @counts = { accepted: 0, closed: 0, dropped_bytes: 0, partitions: 0 }
      @stopping = false
    end

    def start
      @listener = TCPServer.new('127.0.0.1', @listen_port)
      @port = @listener.addr[1]
      @reader, @writer = IO.pipe
      @thread = Thread.new { serve }
      @thread.name = 'soak-partition-proxy'
      self
    rescue IOError, SystemCallError, ThreadError
      [@listener, @reader, @writer].each { |socket| close_socket(socket) }
      raise
    end

    def url(database = 1) = "redis://127.0.0.1:#{@port}/#{database}"

    def partition_for(seconds)
      seconds = duration(seconds)
      @lock.synchronize do
        started = begin_partition(seconds)
        @changed.wait(@lock) while partition_pending?
        raise @failure if @failure

        monotonic - started
      end
    end

    def heal_partition
      @lock.synchronize { @heal_requested = true if @partition_until }
      wake
    end

    def stats
      @lock.synchronize do
        @counts.merge(active_connections: @links.size / 2, partitioned: !@partition_until.nil?,
                      reactor_alive: @thread ? @thread.alive? : false)
      end
    end

    def stop
      @lock.synchronize { @stopping = true }
      wake
      raise 'partition reactor did not stop' if @thread && !@thread.join(3)

      close_socket(@writer)
      close_socket(@reader)
    end

    private

    def duration(seconds)
      seconds = Float(seconds)
      unless seconds.finite? && seconds.positive? && seconds <= MAX_SECONDS
        raise ArgumentError, "partition seconds must be positive and <= #{MAX_SECONDS}"
      end

      seconds
    end

    def begin_partition(seconds)
      raise 'proxy is stopped' if @stopping
      raise 'partition already active' if @partition_until

      started = monotonic
      @partition_until = started + seconds
      @counts[:partitions] += 1
      @pending.each_value(&:clear)
      @links.each_key { |socket| @faulted[socket] = true }
      wake
      started
    end

    def partition_pending? = @partition_until && !@stopping && !@failure

    def serve
      while (sets = @lock.synchronize { poll_sets })
        ready = IO.select(*sets)
        @lock.synchronize { process_ready(ready) unless @stopping }
      end
    rescue IOError, SystemCallError => e
      @lock.synchronize { @failure = e }
    ensure
      @lock.synchronize do
        @links.each_key { |socket| close_pair(socket) }
        close_socket(@listener)
        @partition_until = nil
        @stopping = true
        @changed.broadcast
      end
    end

    def poll_sets
      return if @stopping

      heal_if_due
      read_set = @links.keys.select do |socket|
        @partition_until || @pending.fetch(@links.fetch(socket)).bytesize < BUFFER_BYTES
      end
      write_set = @partition_until ? [] : @pending.keys.reject { |socket| @pending.fetch(socket).empty? }
      wait = @partition_until ? [@partition_until - monotonic, 0].max : 0.5
      [[@reader, @listener, *read_set], write_set, nil, wait]
    end

    def process_ready(ready)
      heal_if_due
      return unless ready

      ready[0].each { |socket| read_ready(socket) }
      ready[1].each { |socket| write_ready(socket) } unless @partition_until
    end

    def heal_if_due
      return unless @heal_requested || (@partition_until && monotonic >= @partition_until)

      @faulted.each_key { |socket| close_pair(socket) }
      @faulted.clear
      @partition_until = nil
      @heal_requested = false
      @changed.broadcast
    end

    def read_ready(socket)
      if socket.equal?(@reader)
        @reader.read_nonblock(4096, exception: false)
      elsif socket.equal?(@listener)
        accept_ready
      elsif @links.key?(socket)
        read_stream(socket)
      end
    end

    def accept_ready
      loop do
        client = @listener.accept_nonblock(exception: false)
        break if client == :wait_readable

        if @links.size / 2 >= MAX_CONNECTIONS
          close_socket(client)
          next
        end
        connect_pair(client)
      end
    end

    def connect_pair(client)
      upstream = Socket.tcp('127.0.0.1', @upstream_port, connect_timeout: 0.2)
      @links[client] = upstream
      @links[upstream] = client
      [client, upstream].each do |socket|
        @pending[socket] = +''.b
        @faulted[socket] = true if @partition_until
      end
      @counts[:accepted] += 1
    rescue SystemCallError, IOError
      close_socket(client)
      close_socket(upstream)
    end

    def read_stream(socket)
      peer = @links.fetch(socket)
      limit = @partition_until ? BUFFER_BYTES : BUFFER_BYTES - @pending.fetch(peer).bytesize
      return if limit.zero?

      bytes = socket.read_nonblock(limit, exception: false)
      return if bytes == :wait_readable
      return close_pair(socket) unless bytes

      if @partition_until
        @counts[:dropped_bytes] += bytes.bytesize
      else
        @pending.fetch(peer) << bytes
      end
    rescue IOError, SystemCallError
      close_pair(socket)
    end

    def write_ready(socket)
      return unless @links.key?(socket)

      buffer = @pending.fetch(socket)
      written = socket.write_nonblock(buffer, exception: false)
      buffer.slice!(0, written) if written.is_a?(Integer)
    rescue IOError, SystemCallError
      close_pair(socket)
    end

    def close_pair(socket)
      peer = @links.delete(socket)
      return unless peer

      @links.delete(peer)
      [socket, peer].each do |stream|
        @pending.delete(stream)
        @faulted.delete(stream)
        close_socket(stream)
      end
      @counts[:closed] += 1
    end

    def wake
      @writer.write_nonblock('.', exception: false) if @writer && !@writer.closed?
    rescue IOError, SystemCallError
      nil
    end

    def close_socket(socket)
      socket.close if socket && !socket.closed?
    rescue IOError, SystemCallError
      nil
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
