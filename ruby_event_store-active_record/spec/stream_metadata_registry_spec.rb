# frozen_string_literal: true

require "spec_helper"
require "ruby_event_store"

module RubyEventStore
  module ActiveRecord
    ::RSpec.describe StreamMetadataRegistry do
      helper = NativeTruncationSpecHelper.new

      mk_serializer = -> do
        case ENV["DATA_TYPE"]
        when /json/
          JSON
        else
          RubyEventStore::Serializers::YAML
        end
      end

      around { |example| helper.run_lifecycle { example.run } }

      let(:inner) { EventRepository.new(serializer: mk_serializer.call) }
      let(:registry) { StreamMetadataRegistry.new(inner, ttl: 0) }
      let(:observer) do
        Client.new(repository: StreamMetadataAwareRepository.new(inner, registry: registry))
      end

      def other_process_client
        Client.new(repository: StreamMetadataAwareRepository.new(inner))
      end

      def event
        RubyEventStore::Event.new
      end

      def postgres?
        ENV["DATABASE_URL"].to_s.include?("postgres")
      end

      def with_uncommitted_tombstone(client, stream_name)
        started = Queue.new
        finish = Queue.new
        thread =
          Thread.new do
            ::ActiveRecord::Base.connection_pool.with_connection do
              ::ActiveRecord::Base.transaction do
                client.tombstone_stream(stream_name)
                started << :inserted
                finish.pop
              end
            end
          rescue StandardError => error
            started << error
          end

        status = started.pop
        raise status if status.is_a?(Exception)

        yield
      ensure
        finish << :commit if finish
        thread&.join
      end

      specify "refuses an :any append after a tombstone whose id was skipped by a reverse-order commit" do
        skip "needs two PostgreSQL connections" unless postgres?

        writer_a = other_process_client
        writer_b = other_process_client
        observer.append(event, stream_name: "stream-a")
        observer.append(event, stream_name: "stream-b")

        with_uncommitted_tombstone(writer_a, "stream-a") do
          writer_b.tombstone_stream("stream-b")

          tombstone_a = writer_a.read.stream("$$stream-a").of_type(StreamMetadataEvents::StreamTombstoned).first
          tombstone_b = observer.read.stream("$$stream-b").of_type(StreamMetadataEvents::StreamTombstoned).first
          expect(tombstone_a).to be_nil
          expect(inner.global_position(tombstone_b.event_id)).to be > 0

          expect { observer.append(event, stream_name: "stream-b") }.to raise_error(StreamTombstoned)
        end

        tombstone_a = observer.read.stream("$$stream-a").of_type(StreamMetadataEvents::StreamTombstoned).first
        tombstone_b = observer.read.stream("$$stream-b").of_type(StreamMetadataEvents::StreamTombstoned).first
        expect(inner.global_position(tombstone_a.event_id)).to be < inner.global_position(tombstone_b.event_id)
        expect(observer.stream_metadata("stream-a")).to be_tombstoned

        expect { observer.append(event, stream_name: "stream-a", expected_version: :any) }.to raise_error(
          StreamTombstoned,
        )
      end

      specify "allows append after a tombstone rolled back with the enclosing transaction" do
        observer.append(event, stream_name: "some")

        ::ActiveRecord::Base.transaction do
          observer.tombstone_stream("some")
          raise ::ActiveRecord::Rollback
        end

        expect(observer.stream_metadata("some")).not_to be_tombstoned
        expect { observer.append(event, stream_name: "some", expected_version: :any) }.not_to raise_error
        expect(observer.read.stream("some").count).to eq(2)
      end

      specify "allows append immediately after rolling back a tombstone observed in the same transaction" do
        client =
          Client.new(
            repository:
              StreamMetadataAwareRepository.new(inner, registry: StreamMetadataRegistry.new(inner, ttl: 5)),
          )
        client.append(event, stream_name: "some")

        ::ActiveRecord::Base.transaction do
          client.tombstone_stream("some")
          expect { client.append(event, stream_name: "some", expected_version: :any) }.to raise_error(StreamTombstoned)
          raise ::ActiveRecord::Rollback
        end

        expect(client.stream_metadata("some")).not_to be_tombstoned
        expect { client.append(event, stream_name: "some", expected_version: :any) }.not_to raise_error
        expect(client.read.stream("some").count).to eq(2)
      end
    end
  end
end
