# frozen_string_literal: true

require 'digest'
require 'securerandom'
require 'fileutils'
require 'json'
require_relative 'store_inventory'

module WurkSoak
  StoreSnapshot = Struct.new(:id, :path, :sha256, :taken_at, :capture_started_at, :owner, keyword_init: true)

  # The filesystem ledger and receipts survive the intentionally discarded store
  # generation. Neither input depends on Redis remembering its own rollback.
  class SnapshotStorage
    OWNER_MARKER = '.wurk-soak-rewind-owner'
    MAX_IMAGE_BYTES = 64 * 1024 * 1024
    MAX_GENERATIONS = 8

    def initialize(server, directory:)
      @server = server
      @directory = File.expand_path(directory)
      @owner = SecureRandom.hex(16).freeze
      @generation = 0
    end

    def capture
      raise 'rewind generation budget exhausted' if @generation >= MAX_GENERATIONS

      started = monotonic
      client = @server.client
      client.call('SAVE')
      source = File.join(@server.dir, 'dump.rdb')
      raise 'snapshot image exceeds owned store budget' if File.size(source) > MAX_IMAGE_BYTES

      id = SecureRandom.hex(12).freeze
      FileUtils.mkdir_p(@directory)
      path = File.join(@directory, "#{id}.rdb").freeze
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |copy|
        File.open(source, 'rb') { |input| IO.copy_stream(input, copy) }
        copy.flush
        copy.fsync
      end
      File.chmod(0o444, path)
      StoreSnapshot.new(id: id, path: path, sha256: Digest::SHA256.file(path).hexdigest.freeze,
                        taken_at: monotonic, capture_started_at: started, owner: @owner).freeze
    ensure
      client&.close
    end

    def verify(snapshot)
      raise 'rewind generation budget exhausted' if @generation >= MAX_GENERATIONS

      unless snapshot.is_a?(StoreSnapshot) && snapshot.owner == @owner &&
             snapshot.path.start_with?("#{File.expand_path(@directory)}/") &&
             Digest::SHA256.file(snapshot.path).hexdigest == snapshot.sha256
        raise ArgumentError, 'checkpoint ownership or checksum does not match this owned store'
      end
    end

    def replace_generation(snapshot)
      @generation += 1
      retained = "#{@server.dir}.generation-#{@generation}"
      raise 'retained generation already exists' if File.exist?(retained) || File.symlink?(retained)

      File.rename(@server.dir, retained)
      Dir.mkdir(@server.dir)
      FileUtils.copy_file(File.join(retained, OWNER_MARKER), File.join(@server.dir, OWNER_MARKER))
      copied = File.join(@server.dir, 'dump.rdb')
      FileUtils.copy_file(snapshot.path, copied)
      unless Digest::SHA256.file(copied).hexdigest == snapshot.sha256
        raise ArgumentError, 'checkpoint bytes changed while installing the image'
      end

      retained
    end

    def persist_receipt(receipt)
      path = File.join(@directory, "#{receipt.fetch('snapshot_id')}-rewind-#{@generation}.json")
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
        file.write(JSON.pretty_generate(receipt))
        file.flush
        file.fsync
      end
      File.chmod(0o444, path)
      { 'path' => path, 'sha256' => Digest::SHA256.file(path).hexdigest }
    end

    private

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
