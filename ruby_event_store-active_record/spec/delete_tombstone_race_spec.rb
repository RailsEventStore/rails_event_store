# frozen_string_literal: true

require "spec_helper"
require "ruby_event_store"
require "ruby_event_store/spec/event_repository_lint"

module RubyEventStore
  module ActiveRecord
    ::RSpec.describe "delete_stream vs tombstone_stream race" do
      helper = NativeTruncationSpecHelper.new
      around { |example| helper.run_lifecycle { example.run } }

      def serializer
        ENV["DATA_TYPE"].to_s.start_with?("json") ? JSON : Serializers::YAML
      end

      def mk_repository
        EventRepository.new(serializer: serializer)
      end

      let(:stream) { Stream.new("Order$1") }

      def append(repository, count)
        records = Array.new(count) { SRecord.new }
        repository.append_to_stream(records, stream, ExpectedVersion.auto)
        records.map(&:event_id)
      end

      def read(repository)
        specification = Specification.new(SpecificationReader.new(repository, Mappers::Default.new))
        repository.read(specification.stream(stream.name).result).map(&:event_id)
      end

      def links
        EventInStream.where(stream: stream.name).order(:id).pluck(:event_id, :position, :truncated_at)
      end

      def tombstone_events
        Event.where(event_type: StreamMetadataEvents::StreamTombstoned.name).count
      end

      def pause_after_metadata_read(repository)
        reached = Queue.new
        resume = Queue.new
        paused = false
        allow(repository).to receive(:stream_metadata).and_wrap_original do |original, paused_stream|
          result = original.call(paused_stream)
          if Thread.current[:pause_after_metadata] && !paused
            paused = true
            reached << true
            resume.pop
          end
          result
        end
        [reached, resume]
      end

      def in_thread
        Thread.new do
          yield
        ensure
          ::ActiveRecord::Base.connection_pool.release_connection
        end
      end

      specify "delete_stream does not unlink a stream tombstoned after the tombstone check" do
        skip "needs concurrent connections" unless helper.supports_concurrent_auto?
        setup = mk_repository
        events = append(setup, 2)
        delete_repository = mk_repository
        delete_client = StreamMetadataAwareRepository.new(delete_repository)
        tombstone_repository = mk_repository
        tombstone_client = StreamMetadataAwareRepository.new(tombstone_repository)

        reached, resume = pause_after_metadata_read(delete_client)
        delete_error = nil
        deleter =
          in_thread do
            Thread.current[:pause_after_metadata] = true
            delete_client.delete_stream(stream)
          rescue => error
            delete_error = error
          end
        raise "delete did not read stream metadata" unless reached.pop(timeout: 5)

        tombstone_error = nil
        begin
          tombstone_client.tombstone_stream(stream, expected_version: ExpectedVersion.any)
        rescue => error
          tombstone_error = error
        end
        resume << true
        raise "delete hung after tombstone" unless deleter.join(5)

        metadata = tombstone_repository.stream_metadata(stream)
        expect(tombstone_error).to be_nil
        expect(metadata).to be_tombstoned
        expect(read(tombstone_repository)).to eq(events)
        expect(tombstone_repository.last_stream_version_and_tombstone(stream)).to eq([2, true])
        expect(links.size).to eq(3)
        expect(delete_error).to be_a(StreamTombstoned)
      end

      specify "concurrent tombstone_stream writes one StreamTombstoned and one sentinel" do
        skip "needs concurrent connections" unless helper.supports_concurrent_auto?
        setup = mk_repository
        events = append(setup, 2)
        first_repository = mk_repository
        first_client = StreamMetadataAwareRepository.new(first_repository)
        second_repository = mk_repository
        second_client = StreamMetadataAwareRepository.new(second_repository)

        reached, resume = pause_after_metadata_read(first_client)
        first_error = nil
        first =
          in_thread do
            Thread.current[:pause_after_metadata] = true
            first_client.tombstone_stream(stream, expected_version: ExpectedVersion.any)
          rescue => error
            first_error = error
          end
        raise "first tombstone did not read stream metadata" unless reached.pop(timeout: 5)

        second_error = nil
        begin
          second_client.tombstone_stream(stream, expected_version: ExpectedVersion.any)
        rescue => error
          second_error = error
        end
        resume << true
        raise "first tombstone hung" unless first.join(5)

        expect(second_error).to be_nil
        expect(read(second_repository)).to eq(events)
        expect(tombstone_events).to eq(1)
        expect(links.size).to eq(3)
        expect(second_repository.last_stream_version_and_tombstone(stream)).to eq([2, true])
        expect(first_error).to be_a(StreamTombstoned)
      end

      specify "delete_stream during an uncommitted tombstone keeps one sentinel" do
        skip "needs concurrent connections" unless helper.supports_concurrent_auto?
        setup = mk_repository
        events = append(setup, 2)
        tombstone_repository = mk_repository
        tombstone_client = StreamMetadataAwareRepository.new(tombstone_repository)
        delete_repository = mk_repository

        reached = Queue.new
        resume = Queue.new
        allow(tombstone_repository).to receive(:materialise_metadata).and_wrap_original do |original, *arguments|
          result = original.call(*arguments)
          reached << true
          resume.pop
          result
        end

        tombstone_error = nil
        tombstoner =
          in_thread do
            tombstone_client.tombstone_stream(stream, expected_version: ExpectedVersion.any)
          rescue => error
            tombstone_error = error
          end
        raise "tombstone did not link the sentinel" unless reached.pop(timeout: 5)

        delete_error = nil
        delete_finished = Queue.new
        deleter =
          in_thread do
            delete_repository.delete_stream(stream)
          rescue => error
            delete_error = error
          ensure
            delete_finished << true
          end

        waited = delete_finished.pop(timeout: 1).nil?
        resume << true
        raise "tombstone hung" unless tombstoner.join(5)
        raise "delete hung" unless deleter.join(5)

        metadata = tombstone_repository.stream_metadata(stream)
        expect(tombstone_error).to be_nil
        expect(metadata).to be_tombstoned
        expect(tombstone_events).to eq(1)
        expect(links.count { |(_, _, truncated_at)| truncated_at }).to eq(1)
        expect(tombstone_repository.last_stream_version_and_tombstone(stream).last).to eq(true)
        expect(read(tombstone_repository) == events || read(tombstone_repository).empty?).to eq(true)
      end
    end
  end
end
