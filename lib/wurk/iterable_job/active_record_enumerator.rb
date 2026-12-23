# frozen_string_literal: true

module Wurk
  module IterableJob
    # Cursor-resumable ActiveRecord iteration helpers for
    # IterableJob#build_enumerator. Behavior parity with Sidekiq's
    # `Sidekiq::Job::Iterable::ActiveRecordEnumerator`: the cursor is the
    # primary key of the last-yielded record, threaded back through AR's
    # `start:` so iteration resumes after an interruption without re-scanning.
    #
    # ActiveRecord is NOT a wurk dependency — these methods simply call the
    # relation's batching API, so they work when the host app has AR and raise
    # a plain NoMethodError otherwise (you can't build a relation without AR).
    #
    # Spec: docs/target/sidekiq-free.md §6.4; Sidekiq wiki Iteration.
    class ActiveRecordEnumerator
      # `all` drops the records of a loaded relation, for a resume only: Rails 7.1 walks
      # those in memory and takes `start:` for the lowest key even with `order: :desc`,
      # so the rows below the cursor were never visited.
      def initialize(relation, cursor: nil, **options)
        @relation = cursor ? relation.all : relation
        @cursor = cursor
        @options = options
      end

      # `[record, record.id]` pairs.
      def records
        ::Enumerator.new(-> { @relation.count }) do |yielder|
          @relation.find_each(**@options, start: @cursor) do |record|
            yielder.yield(record, record.id)
          end
        end
      end

      # `[records_batch, batch.first.id]` pairs. The size lambda is the record
      # count, NOT the batch count — that is what a drop-in app already gets
      # from `enum.size`, so it is preserved deliberately. (Only the lazy
      # `#size` differs from `relations`; the run loop never calls it.)
      def batches
        ::Enumerator.new(-> { @relation.count }) do |yielder|
          @relation.find_in_batches(**@options, start: @cursor) do |batch|
            yielder.yield(batch, batch.first.id)
          end
        end
      end

      # `[relation, id]` pairs, the id of the record the batch starts at (see
      # #batch_start_id). `:batch_size` is normalized to
      # `:of` so callers use one option name across all three helpers. Delete
      # `:batch_size` unconditionally before the `||=` so a caller passing both
      # `:of` and `:batch_size` can't leak `:batch_size` into `in_batches`
      # (which has no such keyword) — upstream's `||=` short-circuits and
      # raises ArgumentError there; valid single-option calls are unaffected.
      def relations
        ::Enumerator.new(-> { relations_size }) do |yielder|
          options = @options.dup
          batch_size = options.delete(:batch_size)
          options[:of] ||= batch_size

          @relation.in_batches(**options, start: @cursor) do |relation|
            yielder.yield(relation, batch_start_id(relation))
          end
        end
      end

      private

      # The key a resume has to start from: the first one in the direction the
      # batches are walked. The relation ActiveRecord yields keeps the caller's
      # own order or none, so a bare `first` returns some other record of the
      # batch, and a resume from there skips the ones in between. A loaded one
      # already holds its records in walking order.
      def batch_start_id(relation)
        return relation.first.id if relation.loaded?

        directions = Array(@options[:order] || :asc).cycle
        relation.reorder(Array(relation.primary_key).zip(directions).to_h).first.id
      end

      def relations_size
        @relation.count.fdiv(@options[:batch_size] || 1000).ceil
      end
    end
  end
end
