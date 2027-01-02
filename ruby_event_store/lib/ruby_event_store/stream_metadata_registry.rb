# frozen_string_literal: true

require "set"

module RubyEventStore
  # In-process set of tombstoned streams. Used by StreamMetadataAwareRepository to refuse appends
  # whose expected version gives no read of the stream to take the tombstone flag from.
  #
  # Used for native writes outside a transaction. Refresh rebuilds the set from the
  # repository's materialised tombstoned stream names. A tombstone in this process marks
  # the cache stale so the next lookup reloads. Lookups inside an open transaction must
  # not use this cache: the same connection can see an uncommitted tombstone.
  class StreamMetadataRegistry
    def initialize(repository, ttl: 5, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @repository = repository
      @ttl = ttl
      @clock = clock
      @tombstoned = Set.new
      @mutex = Mutex.new
    end

    def tombstoned?(stream)
      mutex.synchronize do
        refresh if stale?
        tombstoned.include?(stream.name)
      end
    end

    def tombstone(_stream)
      mutex.synchronize { @refreshed_at = nil }
    end

    private

    attr_reader :repository, :ttl, :clock, :tombstoned, :mutex

    def stale?
      @refreshed_at.nil? || clock.call - @refreshed_at >= ttl
    end

    def refresh
      started_at = clock.call
      tombstoned.replace(Set.new(repository.tombstoned_streams))
      @refreshed_at = started_at
    end
  end
end
