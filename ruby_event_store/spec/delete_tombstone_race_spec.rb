# frozen_string_literal: true

require "spec_helper"
require "ruby_event_store/spec/event_repository_lint"

module RubyEventStore
  ::RSpec.describe "delete_stream vs tombstone_stream race" do
    let(:inner) { InMemoryRepository.new }
    let(:stream) { Stream.new("some") }

    def append(count)
      records = Array.new(count) { SRecord.new }
      inner.append_to_stream(records, stream, ExpectedVersion.auto)
      records.map(&:event_id)
    end

    def read
      inner.read(Specification.new(nil).stream(stream.name).result).map(&:event_id)
    end

    def tombstone_events
      inner
        .read(Specification.new(nil).stream("$$some").result)
        .count { |record| record.event_type.eql?(StreamMetadataEvents::StreamTombstoned.name) }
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

    specify "delete_stream does not unlink a stream tombstoned after the tombstone check" do
      events = append(2)
      delete_client = StreamMetadataAwareRepository.new(inner)
      tombstone_client = StreamMetadataAwareRepository.new(inner)

      reached, resume = pause_after_metadata_read(delete_client)
      delete_error = nil
      deleter =
        Thread.new do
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

      expect(tombstone_error).to be_nil
      expect(tombstone_client.stream_metadata(stream)).to be_tombstoned
      expect(read).to eq(events)
      expect(inner.last_stream_version_and_tombstone(stream)).to eq([2, true])
      expect(delete_error).to be_a(StreamTombstoned)
    end

    specify "concurrent tombstone_stream writes one StreamTombstoned and one sentinel" do
      events = append(2)
      first_client = StreamMetadataAwareRepository.new(inner)
      second_client = StreamMetadataAwareRepository.new(inner)

      reached, resume = pause_after_metadata_read(first_client)
      first_error = nil
      first =
        Thread.new do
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
      expect(read).to eq(events)
      expect(tombstone_events).to eq(1)
      expect(inner.last_stream_version_and_tombstone(stream)).to eq([2, true])
      expect(first_error).to be_a(StreamTombstoned)
    end
  end
end
