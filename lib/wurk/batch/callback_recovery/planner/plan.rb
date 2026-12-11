# frozen_string_literal: true

require 'json'
require 'digest'
module Wurk
  class Batch
    class CallbackRecovery
      class Planner
        class Plan
          attr_reader :event, :raw, :queue, :parent, :entries, :cursor

          def initialize(bid:, event:, raw:, cursor:)
            @bid = bid
            @event = event
            @raw = raw
            tuple = read_tuple(raw)
            @queue = tuple[2]
            @parent = tuple[3]
            @entries = read_entries(tuple[1])
            raise ArgumentError, 'callback plan count disagrees' unless @entries.size == tuple[4]

            @cursor = Integer(cursor, 10)
            raise ArgumentError, 'callback plan cursor outside registry' unless @cursor.between?(0, @entries.size)
          end

          def field = "_wurk_cb_plan:#{event}"
          def cursor_field = "_wurk_cb_cursor:#{event}"
          def prepared_field(position) = "_wurk_cb_prepared:#{event}:#{entries.fetch(position).fetch(0)}"
          def published_field(position) = "_wurk_cb_root_published:#{event}:#{entries.fetch(position).fetch(0)}"

          def item(position)
            index, target, options = entries.fetch(position)
            job = { 'class' => 'Wurk::Batch::CallbackJob', 'args' => [@bid, target, event, options], 'queue' => queue,
                    'retry' => true, 'jid' => Digest::SHA256.hexdigest(JSON.generate([@bid, event, index]))[0, 24] }
            job['bid'] = parent unless parent.empty?
            job
          end

          private

          def read_tuple(raw)
            tuple = JSON.parse(raw)
            unless tuple.is_a?(Array) && tuple.size == 5 && tuple[0] == 1
              raise ArgumentError, 'unsupported callback plan'
            end
            unless tuple[2].is_a?(String) && !tuple[2].empty? && tuple[3].is_a?(String)
              raise ArgumentError, 'unsupported callback plan routing'
            end

            tuple
          end

          def read_entries(raw)
            registry = JSON.parse(raw)
            raise ArgumentError, 'callback registry must be an array' unless registry.is_a?(Array)

            registry.each_with_index.filter_map do |entry, index|
              validate_entry(entry)
              [index, entry[1], entry[2]] if entry[0] == event
            end
          end

          def validate_entry(entry)
            return if entry.is_a?(Array) && entry.size == 3 && entry[1].is_a?(String) && entry[2].is_a?(Hash)

            raise ArgumentError, 'unsupported callback registry entry'
          end
        end
      end
    end
  end
end
