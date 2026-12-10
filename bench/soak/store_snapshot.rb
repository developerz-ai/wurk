# frozen_string_literal: true

require 'digest'
require 'securerandom'
require 'fileutils'
require 'json'
require_relative 'store_inventory'
require_relative 'rewind_report'

module WurkSoak
  StoreSnapshot = Struct.new(:id, :path, :sha256, :taken_at, :capture_started_at, :owner, :format, :files,
                             keyword_init: true) do
    def receipt(before:, after:, retained:, durability:)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      { 'snapshot_id' => id, 'snapshot_sha256' => sha256, 'snapshot_format' => format,
        'snapshot_files' => files.transform_values { |file| file.slice('sha256', 'bytes') },
        'persistence_guarantee' => durability,
        'age_seconds_lower_bound' => now - taken_at, 'age_seconds_upper_bound' => now - capture_started_at,
        'retained_generation' => retained, 'before' => before, 'restored' => after,
        **RewindReport.inventory_difference(before.fetch('entries'), after.fetch('entries')) }
    end
  end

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
      sources = capture_sources
      id = SecureRandom.hex(12).freeze
      FileUtils.mkdir_p(@directory)
      files = copy_images(id, sources)
      path = image_manifest_path(id, files)
      snapshot = StoreSnapshot.new(
        id: id, path: path.freeze, sha256: Digest::SHA256.file(path).hexdigest.freeze,
        taken_at: monotonic, capture_started_at: started, owner: @owner,
        format: @server.snapshot_format.freeze, files:
      ).freeze
      (@snapshots ||= {})[id] = snapshot
      snapshot
    ensure
      client&.close
    end

    def verify(snapshot)
      raise 'rewind generation budget exhausted' if @generation >= MAX_GENERATIONS

      unless owned_snapshot?(snapshot) && owned_file?(snapshot.path) &&
             Digest::SHA256.file(snapshot.path).hexdigest == snapshot.sha256 && valid_files?(snapshot.files)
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
      snapshot.files.each do |name, file|
        copied = File.join(@server.dir, name)
        copy_image(file.fetch('path'), copied)
        unless Digest::SHA256.file(copied).hexdigest == file.fetch('sha256')
          raise ArgumentError, 'checkpoint bytes changed while installing the image'
        end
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

    def capture_sources
      names = @server.snapshot_files
      unless names.size.between?(1, 2) && names.uniq == names && names.all? { |name| File.basename(name) == name }
        raise ArgumentError, 'owned snapshot image names are not bounded basenames'
      end

      sources = names.to_h { |name| [name, File.join(@server.dir, name)] }
      validate_sources!(sources)
      sources
    end

    def validate_sources!(sources)
      regular = sources.values.all? { |path| !File.symlink?(path) && File.file?(path) }
      unless regular && sources.values.sum { |path| File.size(path) } <= MAX_IMAGE_BYTES
        raise 'snapshot images are missing, linked or exceed owned store budget'
      end

      return unless @server.snapshot_format == 'dragonfly-dfs'
      return if Dir.glob(File.join(@server.dir, '*.dfs')).map { |path| File.basename(path) }.sort == sources.keys.sort

      raise ArgumentError, 'native Dragonfly snapshot file set is incomplete or unexpected'
    end

    def copy_images(image_id, sources)
      native = @server.snapshot_format == 'dragonfly-dfs'
      image_directory = File.join(@directory, "#{image_id}.image")
      Dir.mkdir(image_directory, 0o700) if native
      sources.to_h do |name, source|
        destination = native ? File.join(image_directory, name) : File.join(@directory, "#{image_id}.rdb")
        copy_image(source, destination)
        [name.freeze, { 'path' => destination.freeze, 'sha256' => Digest::SHA256.file(destination).hexdigest.freeze,
                        'bytes' => File.size(destination) }.freeze]
      end.freeze
    end

    def image_manifest_path(image_id, files)
      return files.values.first.fetch('path') unless @server.snapshot_format == 'dragonfly-dfs'

      path = File.join(@directory, "#{image_id}.json")
      manifest = { 'format' => @server.snapshot_format,
                   'files' => files.transform_values { |file| file.slice('sha256', 'bytes') } }
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
        file.write(JSON.generate(manifest))
        file.flush
        file.fsync
      end
      File.chmod(0o444, path)
      path
    end

    def owned_snapshot?(snapshot)
      snapshot.is_a?(StoreSnapshot) && snapshot.owner == @owner && @snapshots &&
        @snapshots[snapshot.id].equal?(snapshot) && snapshot.format == @server.snapshot_format &&
        snapshot.files.keys.sort == @server.snapshot_files.sort
    end

    def valid_files?(files)
      files.values.sum { |file| file.fetch('bytes') } <= MAX_IMAGE_BYTES && files.values.all? do |file|
        valid_image?(file)
      end
    end

    def valid_image?(file)
      owned_file?(file.fetch('path')) && File.size(file.fetch('path')) == file.fetch('bytes') &&
        Digest::SHA256.file(file.fetch('path')).hexdigest == file.fetch('sha256')
    end

    def owned_file?(path)
      path.start_with?("#{@directory}/") && !File.symlink?(path) && File.file?(path) &&
        File.realpath(path).start_with?("#{File.realpath(@directory)}/")
    end

    def copy_image(source, destination)
      File.open(destination, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |copy|
        File.open(source, 'rb') { |input| IO.copy_stream(input, copy) }
        copy.flush
        copy.fsync
      end
      File.chmod(0o444, destination)
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
