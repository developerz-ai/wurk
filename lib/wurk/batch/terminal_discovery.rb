# frozen_string_literal: true

require 'digest'
require 'json'
require_relative '../job_retry'
require_relative 'death_handler'

module Wurk
  class Batch
    # Explicit-cohort recovery components. Requiring this file installs no
    # handler, middleware, scheduler or background thread.
    module TerminalDiscovery
      class InvalidReceipt < ArgumentError; end
      class AuthorityUnavailable < StandardError; end
      STORE_ERRORS = [RedisClient::Error, ConnectionPool::Error, ConnectionPool::TimeoutError].freeze

      # The generation is bound by the opted-in job's argument schema. Its
      # publisher owns admission and retention of the matching token ledger.
      Receipt = Data.define(:bid, :jid, :generation) do
        def initialize(bid:, jid:, generation:)
          unless [bid, jid, generation].all? { |value| value.is_a?(String) && !value.empty? }
            raise InvalidReceipt, 'terminal receipt requires string bid, jid and generation'
          end

          super(bid: bid.dup.freeze, jid: jid.dup.freeze, generation: generation.dup.freeze)
        end

        def member = JSON.generate([1, bid, jid, generation])
        def batch_key = "b-#{bid}"
        def tokens_key = "#{batch_key}-delivery-tokens"

        def self.parse(member)
          fields = JSON.parse(member)
          unless fields.is_a?(Array) && fields.size == 4 && fields.first == 1
            raise InvalidReceipt,
                  'unsupported terminal receipt shape'
          end

          new(bid: fields[1], jid: fields[2], generation: fields[3])
        end
      end

      # No arbitrary rendered labels or global job-field heuristics: one
      # explicitly chosen worker class supplies a declared generation argument.
      class Cohort
        def initialize(job_class:, generation_arg: 0)
          raise InvalidReceipt, 'terminal cohort needs a named worker' unless job_class.name.is_a?(String)
          unless generation_arg.is_a?(Integer) && generation_arg >= 0
            raise InvalidReceipt,
                  'generation argument must be a nonnegative integer'
          end

          @name = job_class.name
          @generation_arg = generation_arg
        end

        def receipt(job)
          return unless job['class'] == @name
          raise InvalidReceipt, 'terminal cohort requires an argument array' unless job['args'].is_a?(Array)

          Receipt.new(bid: job.fetch('bid'), jid: job.fetch('jid'),
                      generation: job.fetch('args').fetch(@generation_arg))
        end
      end

      # A lease fences the native terminal mutation and removal of its intent.
      Claim = Data.define(:receipt, :token, :key, :store) do
        def acknowledge(connection, bid:, jid:, expiry:)
          raise InvalidReceipt, 'terminal claim names another delivery' unless bid == receipt.bid && jid == receipt.jid

          Lua::Loader.eval_cached(connection, :terminal_death_ack, keys: keys,
                                                                   argv: [jid, expiry, receipt.generation, token])
        end

        private

        def keys
          base = receipt.batch_key
          [base, "#{base}-jids", "#{base}-died", "#{base}-failed", "#{base}-pkids", receipt.tokens_key, key]
        end
      end

      # Journal authority is a single opaque, versioned sorted-set member.
      # Scores and leases use Redis time; client clock skew cannot hide work.
      class Store
        attr_reader :journal

        def initialize(capsule:, journal:, capacity: 10_000, lease_ms: 60_000)
          raise InvalidReceipt, 'journal must be a nonempty string' unless journal.is_a?(String) && !journal.empty?

          valid_limits = [capacity, lease_ms].all? { |value| value.is_a?(Integer) && value.positive? }
          raise InvalidReceipt, 'capacity and lease must be positive integers' unless valid_limits

          @capsule = capsule
          @journal = journal
          @capacity = capacity
          @lease_ms = lease_ms
        end

        def register(receipt)
          verify_owner!
          redis do |connection|
            Lua::Loader.eval_cached(connection, :terminal_register,
                                    keys: receipt_keys(receipt),
                                    argv: [receipt.jid, receipt.generation, receipt.member, @capacity])
          end
        end

        def state(receipt)
          verify_owner!
          keys = receipt_keys(receipt).values_at(0, 1, 2, 4, 3) + ["#{receipt.batch_key}-failed"]
          redis do |connection|
            Lua::Loader.eval_cached(connection, :terminal_replay,
                                    keys: keys,
                                    argv: [receipt.jid, receipt.generation, receipt.member])
          end
        end

        def due(limit)
          redis { |connection| Lua::Loader.eval_cached(connection, :terminal_due, keys: [journal], argv: [limit]) }
        end

        def redrive_success(receipt)
          values = success_state(receipt)
          return unless values[0] == receipt.generation

          Callbacks.retrying(outage_budget: Callbacks::STORE_OUTAGE_BUDGET) do
            Callbacks.maybe_fire(receipt.bid, pending: values[1].to_i, live: values[2].to_i, kids: values[3].to_i)
          end
        rescue *STORE_ERRORS => e
          raise Wurk::Shutdown, 'terminal success callback authority unavailable', cause: e
        end

        def success_state(receipt)
          redis do |connection|
            connection.pipelined do |pipe|
              pipe.call('HGET', receipt.batch_key, "_wurk_success_generation:#{receipt.jid}")
              pipe.call('HGET', receipt.batch_key, 'pending')
              pipe.call('SCARD', "#{receipt.batch_key}-jids")
              pipe.call('SCARD', "#{receipt.batch_key}-pkids")
            end
          end
        end

        def claim(receipt)
          key = "#{journal}:lease:#{Digest::SHA256.hexdigest(receipt.member)}"
          token = SecureRandom.hex(16)
          accepted = redis do |connection|
            Lua::Loader.eval_cached(connection, :terminal_claim, keys: [key, journal],
                                                                 argv: [token, receipt.member, @lease_ms])
          end
          Claim.new(receipt: receipt, token: token, key: key, store: self) if accepted == 1
        end

        def settle(claim)
          redis do |connection|
            Lua::Loader.eval_cached(connection, :terminal_settle, keys: [claim.key, journal],
                                                                  argv: [claim.token, claim.receipt.member])
          end
        end

        def with_context
          outer = Thread.current[:wurk_capsule]
          Thread.current[:wurk_capsule] = @capsule
          yield
        ensure
          Thread.current[:wurk_capsule] = outer
        end

        private

        def receipt_keys(receipt)
          base = receipt.batch_key
          [base, receipt.tokens_key, journal, "#{base}-jids", "#{base}-died"]
        end

        def redis(&) = @capsule.redis_pool.with(&)

        def verify_owner!
          active = Thread.current[:wurk_capsule]
          raise AuthorityUnavailable, 'terminal store belongs to another capsule' if active && !active.equal?(@capsule)
        end
      end

      # Install explicitly instead of DeathHandler for this capsule. Only the
      # selected cohort hands off to discovery; legacy work retains its handler.
      class Producer
        def initialize(store:, cohort:)
          @store = store
          @cohort = cohort
        end

        def call(job, exception)
          receipt = required_receipt(job)
          return DeathHandler.call(job, exception) unless receipt

          register(receipt)
        end

        private

        def required_receipt(job)
          @cohort.receipt(job)
        rescue InvalidReceipt, IndexError => e
          raise JobRetry::TerminalRegistrationFailed, 'invalid required terminal receipt', cause: e
        end

        def register(receipt)
          @store.register(receipt)
        rescue AuthorityUnavailable, *STORE_ERRORS => e
          raise JobRetry::TerminalRegistrationFailed, 'required terminal registration refused', cause: e
        end
      end

      # Install outside the batch middleware. A durable accepted intent or
      # completed terminal state retires a reclaimed copy without running it.
      class ReplayGuard
        def initialize(store, cohort)
          @store = store
          @cohort = cohort
        end

        def call(_worker, job, _queue, &)
          receipt = required_receipt(job)
          return yield unless receipt

          case authority_state(receipt)
          when 0 then with_receipt(job, receipt, &)
          when 1
            @store.redrive_success(receipt)
            raise JobRetry::Skip
          when 2 then raise JobRetry::Skip
          else raise Wurk::Shutdown, 'terminal replay authority unavailable'
          end
        end

        private

        def required_receipt(job)
          @cohort.receipt(job)
        rescue InvalidReceipt, IndexError => e
          raise Wurk::Shutdown, 'invalid terminal replay authority', cause: e
        end

        def authority_state(receipt)
          @store.state(receipt)
        rescue *STORE_ERRORS
          Thread.handle_interrupt(Wurk::Shutdown => :immediate) { sleep(0.05) }
          retry
        rescue InvalidReceipt, AuthorityUnavailable => e
          raise Wurk::Shutdown, 'terminal replay authority unavailable', cause: e
        end

        def with_receipt(job, receipt)
          previous = job.instance_variable_get(:@wurk_terminal_receipt)
          job.instance_variable_set(:@wurk_terminal_receipt, receipt)
          yield
        ensure
          job.instance_variable_set(:@wurk_terminal_receipt, previous)
        end
      end

      # One fixed, bounded due snapshot. Claims rescore by their Redis lease
      # horizon, so a busy/refused receipt does not monopolize the next pass.
      class Scanner
        def initialize(store:, limit: 10)
          raise InvalidReceipt, 'scan limit must be a positive integer' unless limit.is_a?(Integer) && limit.positive?

          @store = store
          @limit = limit
        end

        def call
          result = { selected: 0, claimed: 0, completed: 0, fenced: 0, retained: 0 }
          @store.with_context do
            members = @store.due(@limit)
            result[:selected] = members.size
            members.each { |member| project(member, result) }
          end
          result
        end

        private

        def project(member, result)
          receipt = Receipt.parse(member)
          claim = @store.claim(receipt)
          return unless claim

          result[:claimed] += 1
          completed = DeathHandler.record(receipt.bid, receipt.jid, replay: true, fence: claim)
          if @store.settle(claim) == 1
            result[completed ? :completed : :fenced] += 1
          else
            result[:retained] += 1
          end
        rescue *STORE_ERRORS
          result[:retained] += 1
        end
      end
    end
  end
end
