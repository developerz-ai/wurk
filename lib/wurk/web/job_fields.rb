# frozen_string_literal: true

require 'json'

module Wurk
  class Web
    # Reading jobs for display. A payload is whatever the client that pushed it
    # wrote: a timestamp can be text, a class a number, a string broken UTF-8.
    # Such a value costs its own field, never the page it is on.
    module JobFields
      UNREADABLE = [::ArgumentError, ::TypeError, ::NoMethodError, ::RangeError, ::EncodingError, ::JSON::JSONError].freeze
      # Levels of nesting kept of a value JSON cannot carry whole.
      DEPTH = 50

      module_function

      # What every row of a job starts with.
      def job(record)
        {
          jid: text { record.jid },
          klass: text { record.display_class },
          args: read { record.display_args },
          queue: text { record.queue },
          enqueued_at: epoch { record.enqueued_at },
          created_at: epoch { record.created_at }
        }
      end

      # The block's value, nil when the job makes it raise.
      def read
        yield
      rescue *UNREADABLE
        nil
      end

      def epoch(&) = read(&)&.to_f

      # A name as text: JSON for one that is not a string.
      def text(&)
        value = read(&)
        value.nil? || value.is_a?(::String) ? value : read { ::Wurk.dump_json(value) }
      end

      # `row`, with what JSON cannot say (broken UTF-8, an infinite number, a
      # bottomless nesting) taken out.
      def encodable(row)
        ::JSON.generate(row)
        row
      rescue *UNREADABLE
        clean(row)
      end

      def clean(value, depth = 0)
        return if depth > DEPTH

        case value
        when ::Hash then value.to_h { |key, item| [clean(key), clean(item, depth + 1)] }
        when ::Array then value.map { |item| clean(item, depth + 1) }
        when ::String then utf8(value)
        when ::Float then value if value.finite?
        else value
        end
      end

      def utf8(string) = string.encode(::Encoding::UTF_8, invalid: :replace, undef: :replace).scrub
    end
  end
end
