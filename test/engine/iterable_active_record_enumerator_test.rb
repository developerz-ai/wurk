# frozen_string_literal: true

require_relative '../engine_test_helper'

# The ActiveRecord enumerators against real batching SQL. A run is interrupted
# before a batch, the cursor saved for that batch is handed to a fresh
# enumerator, and every record has to have been visited: a cursor at the wrong
# end of a batch skips the rest of it with no error anywhere.
class IterableActiveRecordEnumeratorTest < Wurk::Test::EngineCase
  class Database < ActiveRecord::Base
    self.abstract_class = true
  end

  class Row < Database
    self.table_name = 'iterable_rows'
  end

  TOTAL = 10
  BATCH = 3
  ALL = (1..TOTAL).to_a.freeze

  # The interrupted batch: right after the first one, and one from the middle.
  STOPS = { 'the first batch' => 1, 'a middle batch' => 2 }.freeze

  # `rank` runs against `id`, so a cursor read in the caller's order instead of
  # the walk's points at the wrong row.
  RELATIONS = {
    'the whole table' => -> { Row.all },
    'a filtered relation' => -> { Row.where(rank: 0..) },
    'a relation with its own order' => -> { Row.order(rank: :asc) },
    'a loaded relation' => -> { Row.all.load }
  }.freeze

  ENUMERATORS = {
    records: { build: :active_record_records_enumerator, ids: ->(record) { [record.id] } },
    batches: { build: :active_record_batches_enumerator, ids: ->(batch) { batch.map(&:id) } },
    relations: { build: :active_record_relations_enumerator, ids: lambda(&:ids) }
  }.freeze

  class Job
    include Wurk::IterableJob

    def each_iteration(*); end
  end

  def setup
    super
    Database.establish_connection(adapter: 'sqlite3', database: ':memory:')
    Database.connection.create_table(:iterable_rows) { |t| t.integer :rank }
    ALL.each { |id| Row.create!(id: id, rank: TOTAL - id) }
    @job = Job.new
  end

  def teardown
    Database.remove_connection
  ensure
    super
  end

  ENUMERATORS.each_key do |kind|
    %i[asc desc].each do |order|
      RELATIONS.each do |label, relation|
        STOPS.each do |stop, index|
          name = "test_#{kind}_#{order}_over_#{label}_resumed_after_#{stop}_visits_every_row".tr(' ', '_')

          define_method(name) do
            assert_resume_visits_all(kind, order, relation, index)
          end
        end
      end
    end
  end

  %i[asc desc].each do |order|
    define_method(:"test_relations_#{order}_cursor_is_the_end_the_batch_starts_at") do
      cursors = enumerate(:relations, order, Row.all).map { |_, cursor| cursor }

      assert_equal(order == :asc ? [1, 4, 7, 10] : [10, 7, 4, 1], cursors)
    end
  end

  def test_relations_with_load_resumes_descending
    cursors = @job.active_record_relations_enumerator(Row.all, cursor: nil, batch_size: BATCH, order: :desc, load: true)
                  .map { |_, cursor| cursor }

    assert_equal [10, 7, 4, 1], cursors
  end

  private

  def assert_resume_visits_all(kind, order, relation, index)
    ids = ENUMERATORS.fetch(kind).fetch(:ids)
    items = enumerate(kind, order, relation.call).to_a
    before = items.first(index).flat_map { |item, _| ids.call(item) }
    resumed = enumerate(kind, order, relation.call, items.fetch(index).last).flat_map { |item, _| ids.call(item) }

    assert_equal ALL, (before + resumed).sort, 'each row exactly once across the interruption'
  end

  def enumerate(kind, order, relation, cursor = nil)
    options = kind == :records ? {} : { batch_size: BATCH }
    @job.public_send(ENUMERATORS.fetch(kind).fetch(:build), relation, cursor: cursor, order: order, **options)
  end
end
