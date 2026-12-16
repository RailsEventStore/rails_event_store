# frozen_string_literal: true

module RubyEventStore
  module ActiveRecord
    # Scavenge strategy (see the "scavenge strategy" lint) for the tables of EventRepository
    # with the native truncation migrations in. It only runs SQL when the scavenger runner,
    # a separate gem, calls it.
    #
    # Hidden entries are rows of event_store_events_in_streams with truncated_at set. MARK
    # sets truncated_at on the rows up to a row id, SWEEP deletes rows marked before a cutoff.
    # A batch selects row ids first and then writes them with one statement that checks the
    # state again, so an entry marked or shown again in between is left alone. The ids are
    # selected apart because MySQL takes no LIMIT in a subquery of IN. PURGE deletes the rows
    # of a batch, then, in the same transaction, the rows of event_store_events no row of
    # event_store_events_in_streams points to any more, so the foreign key on event_id holds.
    # With purge_system_stream_links links from system streams (names starting with "$", but
    # not meta streams "$$") do not keep an event alive: once no other stream links to it, PURGE
    # deletes those links before the event.
    class ScavengeStrategy
      def initialize(model_factory: WithDefaultModels.new)
        @model_factory = model_factory
      end

      def streams(after:, limit:)
        scope = metadata_klass.order(:stream).limit(limit)
        scope = scope.where(metadata_klass.arel_table[:stream].gt(after)) if after
        scope.pluck(:stream).map { |name| Stream.new(name) }
      end

      def plan(stream, now:, sweep_before:, purge: false, purge_system_stream_links: false)
        boundaries = boundaries(stream, now)
        boundary = boundaries.values.max
        sweepable = sweepable(stream, sweep_before)
        Scavenger::Plan.new(
          stream: stream,
          boundary: boundary,
          reasons: boundaries.keys,
          to_mark: count(markable(stream, boundary)),
          to_sweep: count(sweepable),
          to_purge:
            purge ? count(sweepable.where(linked_elsewhere(stream, purge_system_stream_links).exists.not)) : 0,
        )
      end

      def mark(plan, batch_size, now:)
        ids = markable(plan.stream, plan.boundary).order(id: :asc).limit(batch_size).pluck(:id)
        stream_klass.where(id: ids, truncated_at: nil).update_all(truncated_at: now)
      end

      def sweep(stream, batch_size, before:)
        ids = sweepable(stream, before).order(id: :asc).limit(batch_size).pluck(:id)
        delete_swept(ids, before)
      end

      def purge(stream, batch_size, before:, purge_system_stream_links: false)
        stream_klass.transaction do
          rows = sweepable(stream, before).order(id: :asc).limit(batch_size).pluck(:id, :event_id)
          links = delete_swept(rows.map(&:first), before)
          event_ids = rows.map(&:last)
          delete_system_stream_links(event_ids) if purge_system_stream_links
          [links, event_klass.where(event_id: event_ids).where(links_to_event.exists.not).delete_all]
        end
      end

      private

      def boundaries(stream, now)
        truncated_upto_id, soft_deleted_at, max_count, max_age =
          metadata_klass.where(stream: stream.name).pick(:truncated_upto_id, :soft_deleted_at, :max_count, :max_age)
        {
          (soft_deleted_at ? :soft_delete : :truncate_before) => truncated_upto_id,
          :max_count => (visible(stream).order(id: :desc).offset(max_count).pick(:id) if max_count),
          :max_age => (visible(stream).where(stream_table[:created_at].lt(now - max_age)).maximum(:id) if max_age),
        }.compact
      end

      def delete_swept(ids, before)
        stream_klass.where(id: ids).where(stream_table[:truncated_at].lt(before)).delete_all
      end

      # Links of the given events that no stream other than system streams links to any more.
      def delete_system_stream_links(event_ids)
        delete_rows(stream_klass.where(event_id: event_ids).where(links_of_event(not_system_stream(others)).exists.not))
      end

      # Row ids are selected apart, as MySQL takes no subquery on the table it deletes from.
      # Elsewhere the subquery works, so mutant's removal of pluck is equivalent.
      # mutant:disable
      def delete_rows(scope)
        stream_klass.where(id: scope.pluck(:id)).delete_all
      end

      # Rows linking the event of a row of the stream to another stream; without system streams
      # when their links do not keep events.
      def linked_elsewhere(stream, purge_system_stream_links)
        condition = others[:stream].not_eq(stream.name)
        condition = condition.and(not_system_stream(others)) if purge_system_stream_links
        links_of_event(condition)
      end

      # Other rows linking the event of a row, matching condition.
      def links_of_event(condition)
        Arel::SelectManager.new(others).project(others[:id]).where(others[:event_id].eq(stream_table[:event_id]).and(condition))
      end

      def others
        stream_table.alias("others")
      end

      def not_system_stream(table)
        table[:stream].does_not_match("$%").or(table[:stream].matches("$$%"))
      end

      # Rows linking the event of a row of event_store_events to any stream.
      def links_to_event
        stream_table.project(stream_table[:id]).where(stream_table[:event_id].eq(event_klass.arel_table[:event_id]))
      end

      def visible(stream)
        stream_klass.where(stream: stream.name, truncated_at: nil)
      end

      def count(scope)
        scope.pick(stream_table[:id].count)
      end

      # Without a boundary "id <= NULL" matches nothing.
      def markable(stream, boundary)
        visible(stream).where(stream_table[:id].lteq(boundary))
      end

      def sweepable(stream, before)
        stream_klass
          .where(stream: stream.name)
          .where(stream_table[:truncated_at].lt(before))
          .where.not(event_id: stream_klass.where(stream: StreamMetadata.meta_stream(stream).name).select(:event_id))
          .where.not(id: anchor_ids(stream))
      end

      # The entries that are never swept: the one with the highest position, which keeps the
      # last stream version, and the newest one. They are the same entry unless entries without
      # a position were added after the last positioned one.
      def anchor_ids(stream)
        entries = stream_klass.where(stream: stream.name)
        [entries.where.not(position: nil).order(position: :desc).pick(:id), entries.maximum(:id)]
      end

      def event_klass
        model_klasses.first
      end

      def stream_klass
        model_klasses.last
      end

      def model_klasses
        @model_klasses ||= @model_factory.call
      end

      def stream_table
        stream_klass.arel_table
      end

      # Any subclass with the table name set reads the same rows, so mutant's superclass mutation is equivalent.
      # mutant:disable
      def metadata_klass
        @metadata_klass ||= Class.new(stream_klass.superclass) { self.table_name = "event_store_streams_metadata" }
      end
    end
  end
end
