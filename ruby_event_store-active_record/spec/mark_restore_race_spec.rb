# frozen_string_literal: true

require "spec_helper"
require "ruby_event_store"
require "ruby_event_store/spec/event_repository_lint"

module RubyEventStore
  module ActiveRecord
    ::RSpec.describe "mark vs restore race" do
      helper = NativeTruncationSpecHelper.new
      around { |example| helper.run_lifecycle { example.run } }

      let(:repository) do
        EventRepository.new(serializer: ENV["DATA_TYPE"].to_s.start_with?("json") ? JSON : Serializers::YAML)
      end
      let(:decorated) { StreamMetadataAwareRepository.new(repository) }
      let(:strategy) { ScavengeStrategy.new }
      let(:stream) { Stream.new("Order$1") }
      let(:specification) { Specification.new(SpecificationReader.new(repository, Mappers::Default.new)) }

      def append(count)
        records = Array.new(count) { SRecord.new }
        repository.append_to_stream(records, stream, ExpectedVersion.auto)
        records.map(&:event_id)
      end

      def write_soft_delete
        repository.append_stream_metadata(
          SRecord.new(
            event_type: StreamMetadataEvents::StreamSoftDeleted.name,
            data: {
              "stream" => stream.name,
            },
          ),
          stream,
          ExpectedVersion.any,
        )
      end

      def read
        repository.read(specification.stream(stream.name).result).map(&:event_id)
      end

      def hidden_truncated_at
        EventInStream.where(stream: stream.name).order(:id).pluck(:truncated_at)
      end

      def pause_after_ids_selected
        selected = Queue.new
        resume = Queue.new
        paused = false
        allow_any_instance_of(::ActiveRecord::Relation).to receive(:pluck).and_wrap_original do |original, *columns|
          result = original.call(*columns)
          if Thread.current[:pause_mark] && !paused && columns.eql?([:id])
            paused = true
            selected << true
            resume.pop
          end
          result
        end
        [selected, resume]
      end

      def race_mark_against_restore(&mark)
        selected, resume = pause_after_ids_selected
        marker =
          Thread.new do
            Thread.current[:pause_mark] = true
            mark.call
          ensure
            ::ActiveRecord::Base.connection_pool.release_connection
          end
        raise "mark did not select row ids" unless selected.pop(timeout: 5)
        decorated.restore_stream(stream, expected_version: ExpectedVersion.any)
        resume << true
        raise "mark hung after restore" unless marker.join(5)
        marker.value
      end

      specify "native mark_truncated leaves restored entries visible" do
        skip "needs concurrent connections" unless helper.supports_concurrent_auto?
        events = append(3)
        write_soft_delete

        race_mark_against_restore { repository.mark_truncated(stream, 10) }

        expect(repository.stream_metadata(stream)).not_to be_soft_deleted
        expect(read).to eq(events)
        expect(hidden_truncated_at).to eq([nil, nil, nil])
      end

      specify "scavenge strategy mark leaves restored entries visible" do
        skip "needs concurrent connections" unless helper.supports_concurrent_auto?
        events = append(3)
        write_soft_delete
        EventInStream.where(stream: stream.name).update_all(truncated_at: nil)
        plan = strategy.plan(stream, now: Time.now.utc, sweep_before: Time.now.utc)

        race_mark_against_restore { strategy.mark(plan, 10, now: Time.now.utc) }

        expect(repository.stream_metadata(stream)).not_to be_soft_deleted
        expect(read).to eq(events)
        expect(hidden_truncated_at).to eq([nil, nil, nil])
      end
    end
  end
end
