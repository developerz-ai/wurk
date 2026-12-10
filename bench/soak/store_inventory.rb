# frozen_string_literal: true

require 'json'
require 'digest'
require 'wurk/fetcher/private_list_key'

module WurkSoak
  # Positive payload/owner observations only. Unknown schemas or capacity refuse
  # the rewind; they never become a broad time-window loss exception.
  class StoreInventory
    class InvalidInventory < RuntimeError; end

    MAX_ENTRIES = 10_000
    MAX_SCAN_PAGES = 256

    def initialize(client, limit: MAX_ENTRIES)
      @client = client
      @limit = limit
      @entries = Hash.new { |hash, jid| hash[jid] = [] }
      @count = 0
    end

    def call
      queue_keys.each { |key| read_container(key, 'list') }
      %w[schedule retry dead].each { |key| read_container(key, 'zset') }
      { 'entries' => @entries.sort.to_h, 'payload_count' => @count }
    end

    private

    def queue_keys
      cursor = '0'
      keys = []
      MAX_SCAN_PAGES.times do
        cursor, found = @client.call('SCAN', cursor, 'MATCH', 'queue:*', 'COUNT', 512)
        keys.concat(found)
        return keys.uniq.sort if cursor == '0'
      end
      raise InvalidInventory, 'owned store scan exceeded its bounded inventory budget'
    end

    def read_container(key, type)
      actual = @client.call('TYPE', key)
      return if actual == 'none'
      raise InvalidInventory, "unexpected storage type for #{key}" unless actual == type

      command = type == 'list' ? 'LRANGE' : 'ZRANGE'
      rows = @client.call(command, key, 0, @limit - @count)
      raise InvalidInventory, 'payload inventory exceeded its entry budget' if @count + rows.size > @limit

      ttl = @client.call('PTTL', key)
      rows.each { |raw| record(key, type, ttl, raw) }
    end

    def record(key, type, ttl, raw)
      job = parse_payload(raw)
      owner = Wurk::Fetcher::PrivateListKey.parse_full(key) if type == 'list'
      public_key = owner ? owner.first : key
      if type == 'list' && public_key != 'queue:soak'
        raise InvalidInventory, 'queue container does not match payload ownership'
      end

      @entries[job.fetch('jid')] << {
        'key' => key, 'storage' => storage_kind(key, type, owner),
        'owner' => owner, 'class' => job.fetch('class'), 'queue' => job.fetch('queue'),
        'bid' => job['bid'], 'pttl' => ttl, 'payload_sha256' => Digest::SHA256.hexdigest(raw)
      }
      @count += 1
    end

    def parse_payload(raw)
      job = JSON.parse(raw)
      unless job.is_a?(Hash) && job['jid'].is_a?(String) && !job['jid'].empty? &&
             job['class'].is_a?(String) && job['queue'] == 'soak'
        raise InvalidInventory, 'payload does not prove ownership by this harness'
      end

      job
    rescue JSON::ParserError
      raise InvalidInventory, 'stored payload is not valid JSON'
    end

    def storage_kind(key, type, owner)
      return 'private' if owner

      type == 'list' ? 'queue' : key
    end
  end
end
