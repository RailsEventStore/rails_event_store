# frozen_string_literal: true

# Concurrent benchmark for the stream metadata lock.
# Not loaded by the normal spec suite.
#
#   cd ruby_event_store-active_record
#   RES_ROOT=/path/to/checkout \
#   DATABASE_URL=postgres://postgres:secret@127.0.0.1:5432/rails_event_store \
#   DATA_TYPE=binary \
#   bundle exec ruby benchmark/concurrent_stream_metadata_lock.rb
#
# MySQL:
#   DATABASE_URL=mysql2://root:secret@127.0.0.1:3306/rails_event_store
#
# RES_ROOT defaults to the repository that contains this script.
# LEVELS defaults to 1,4,16,32. OPS_PER_THREAD defaults to 20.
# BACKGROUND_SECONDS defaults to 3.
# The connection pool is sized for two groups of LEVELS.max threads.
# Prints one JSON object per scenario run.

require "etc"
require "json"
require "securerandom"

ROOT = File.expand_path(ENV.fetch("RES_ROOT", File.expand_path("../..", __dir__)))
$LOAD_PATH.unshift(
  File.join(ROOT, "ruby_event_store/lib"),
  File.join(ROOT, "ruby_event_store-active_record/lib"),
)

require File.join(ROOT, "ruby_event_store/lib/ruby_event_store")
require File.join(ROOT, "ruby_event_store-active_record/lib/ruby_event_store/active_record")
require File.join(ROOT, "support/helpers/migrator")

LEVELS = ENV.fetch("LEVELS", "1,4,16,32").split(",").map { |level| Integer(level) }
SCENARIOS = ENV.fetch("SCENARIOS", "concurrent_delete_plain,concurrent_metadata_new_streams,same_stream_contention,background,scavenged_with_admin").split(",")
OPS = Integer(ENV.fetch("OPS_PER_THREAD", "20"))
BACKGROUND_SECONDS = Float(ENV.fetch("BACKGROUND_SECONDS", "3"))
POOL = (LEVELS.max * 2) + 8

module Bench
  module_function

  def connect
    url = ENV.fetch("DATABASE_URL")
    ActiveRecord::Base.establish_connection(url)
    config = ActiveRecord::Base.connection_db_config.configuration_hash.merge(pool: POOL)
    ActiveRecord::Base.establish_connection(config)
  end

  def template_directory
    url = ENV.fetch("DATABASE_URL")
    return "postgres" if url.include?("postgres")
    return "mysql" if url.include?("mysql")
  end

  def templates
    File.join(ROOT, "ruby_event_store-active_record/lib/ruby_event_store/active_record/generators/templates")
  end

  def migrate(name, directory = template_directory)
    root = directory ? File.join(templates, directory) : templates
    Migrator.new(root).run_migration(name, connection: ActiveRecord::Base.connection)
  end

  def reset_schema
    connection = ActiveRecord::Base.connection
    %w[event_store_streams_metadata event_store_events_in_streams event_store_events].each do |table|
      connection.drop_table(table, if_exists: true)
    end
    migrate("create_event_store_events")
    migrate("add_truncated_at_to_event_store_events_in_streams")
    migrate("create_event_store_streams_metadata", nil)
  end

  def repository
    RubyEventStore::ActiveRecord::EventRepository.new(serializer: RubyEventStore::Serializers::YAML)
  end

  def stream(name)
    RubyEventStore::Stream.new(name)
  end

  def event
    RubyEventStore::Record.new(
      event_id: SecureRandom.uuid,
      data: {},
      metadata: {},
      event_type: "bench",
      timestamp: Time.now.utc,
      valid_at: Time.now.utc,
    )
  end

  def metadata_record(type, stream, data = {})
    RubyEventStore::Record.new(
      event_id: SecureRandom.uuid,
      event_type: "RubyEventStore::StreamMetadataEvents::#{type}",
      data: { "stream" => stream.name }.merge(data),
      metadata: {},
      timestamp: Time.now.utc,
      valid_at: Time.now.utc,
    )
  end

  def append(repository, stream, count)
    records = Array.new(count) { event }
    repository.append_to_stream(records, stream, RubyEventStore::ExpectedVersion.auto)
  end

  def percentile(values, fraction)
    return nil if values.empty?

    sorted = values.sort
    sorted[[(sorted.length * fraction).ceil - 1, 0].max]
  end

  def summarize(latencies, elapsed, errors)
    {
      ops: latencies.size,
      errors: errors.size,
      deadlocks: errors.count("deadlock"),
      lock_wait_timeouts: errors.count("lock_wait_timeout"),
      retries: 0,
      error_classes: errors.tally,
      elapsed_s: elapsed.round(3),
      throughput_ops_s: elapsed.positive? ? (latencies.size / elapsed).round(2) : nil,
      p50_ms: percentile(latencies, 0.50)&.round(3),
      p95_ms: percentile(latencies, 0.95)&.round(3),
      p99_ms: percentile(latencies, 0.99)&.round(3),
    }
  end

  def classify(error)
    message = error.message.to_s
    return "deadlock" if error.is_a?(ActiveRecord::Deadlocked) || message.match?(/deadlock/i)
    return "lock_wait_timeout" if error.is_a?(ActiveRecord::LockWaitTimeout) || message.match?(/lock wait timeout/i)
    return "refused" if error.is_a?(RubyEventStore::StreamTombstoned)

    error.class.name
  end

  def run_threads(count)
    latencies = Queue.new
    errors = Queue.new
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    threads =
      count.times.map do |index|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            yield index, latencies, errors
          end
        rescue => error
          errors << classify(error)
        end
      end
    threads.each(&:join)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    collected = []
    collected << latencies.pop until latencies.empty?
    failed = []
    failed << errors.pop until errors.empty?
    [collected, elapsed, failed]
  end

  def timed(latencies, errors)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    latencies << ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0)
  rescue => error
    errors << classify(error)
  end

  def adapter
    ENV.fetch("DATABASE_URL").split(":", 2).first
  end

  def emit(scenario, level, payload)
    puts JSON.generate({ scenario: scenario, level: level, adapter: adapter }.merge(payload))
    $stdout.flush
  end

  def specification(repository)
    RubyEventStore::Specification.new(
      RubyEventStore::SpecificationReader.new(repository, RubyEventStore::Mappers::Default.new),
    )
  end

  def sentinel_links(stream)
    repository = self.repository
    repository
      .read(specification(repository).stream(stream.name).limit(10_000).result)
    ActiveRecord::Base.connection.select_value(<<~SQL)
      SELECT COUNT(*)
      FROM event_store_events_in_streams links
      INNER JOIN event_store_events events ON events.event_id = links.event_id
      WHERE links.stream = #{ActiveRecord::Base.connection.quote(stream.name)}
        AND events.event_type = 'RubyEventStore::StreamMetadataEvents::StreamTombstoned'
    SQL
  end
end

ActiveRecord::Migration.verbose = false
Bench.connect
Bench.reset_schema

puts JSON.generate(
  {
    scenario: "environment",
    adapter: Bench.adapter,
    ruby: RUBY_VERSION,
    rails: ActiveRecord::VERSION::STRING,
    database: ActiveRecord::Base.connection.select_value("SELECT VERSION()"),
    pool: POOL,
    levels: LEVELS,
    ops_per_thread: OPS,
    background_seconds: BACKGROUND_SECONDS,
    cpus: Etc.nprocessors,
    res_root: ROOT,
    repository_source: RubyEventStore::ActiveRecord::EventRepository.instance_method(:delete_stream).source_location.first,
  },
)
$stdout.flush

LEVELS.each do |level|
  next unless SCENARIOS.include?("concurrent_delete_plain")
  Bench.reset_schema
  names = Array.new(level * OPS) { |index| "del-#{level}-#{index}" }
  repo = Bench.repository
  names.each { |name| Bench.append(repo, Bench.stream(name), 3) }
  ActiveRecord::Base.connection_pool.disconnect!

  latencies, elapsed, errors =
    Bench.run_threads(level) do |index, latencies, errors|
      repository = Bench.repository
      OPS.times do |offset|
        name = names[(index * OPS) + offset]
        Bench.timed(latencies, errors) { repository.delete_stream(Bench.stream(name)) }
      end
    end
  Bench.emit("concurrent_delete_plain", level, Bench.summarize(latencies, elapsed, errors))
end

LEVELS.each do |level|
  next unless SCENARIOS.include?("concurrent_metadata_new_streams")
  Bench.reset_schema
  ActiveRecord::Base.connection_pool.disconnect!
  latencies, elapsed, errors =
    Bench.run_threads(level) do |index, latencies, errors|
      repository = Bench.repository
      OPS.times do |offset|
        stream = Bench.stream("meta-#{level}-#{index}-#{offset}")
        Bench.append(repository, stream, 2)
        kind = offset % 3
        Bench.timed(latencies, errors) do
          case kind
          when 0
            repository.append_stream_metadata(
              Bench.metadata_record("StreamTombstoned", stream),
              stream,
              RubyEventStore::ExpectedVersion.any,
            )
          when 1
            repository.append_stream_metadata(
              Bench.metadata_record("StreamMetadataChanged", stream, "max_count" => 10, "max_age" => nil),
              stream,
              RubyEventStore::ExpectedVersion.any,
            )
          else
            repository.append_stream_metadata(
              Bench.metadata_record("StreamTruncated", stream, "before_position" => 1),
              stream,
              RubyEventStore::ExpectedVersion.any,
            )
          end
        end
      end
    end
  Bench.emit("concurrent_metadata_new_streams", level, Bench.summarize(latencies, elapsed, errors))
end

LEVELS.each do |level|
  next unless SCENARIOS.include?("same_stream_contention")
  Bench.reset_schema
  stream = Bench.stream("same-#{level}")
  repo = Bench.repository
  Bench.append(repo, stream, 5)
  ActiveRecord::Base.connection_pool.disconnect!

  latencies, elapsed, errors =
    Bench.run_threads(level) do |index, latencies, errors|
      repository = Bench.repository
      client = RubyEventStore::StreamMetadataAwareRepository.new(repository)
      OPS.times do |offset|
        Bench.timed(latencies, errors) do
          case (index + offset) % 3
          when 0
            client.tombstone_stream(stream, expected_version: RubyEventStore::ExpectedVersion.any)
          when 1
            client.delete_stream(stream)
          else
            repository.append_stream_metadata(
              Bench.metadata_record("StreamMetadataChanged", stream, "max_count" => 5, "max_age" => nil),
              stream,
              RubyEventStore::ExpectedVersion.any,
            )
          end
        end
      end
    end

  check = Bench.repository
  tombstones =
    check.read(Bench.specification(check).stream("$$#{stream.name}").result).count do |record|
      record.event_type.end_with?("StreamTombstoned")
    end
  history = check.read(Bench.specification(check).stream(stream.name).result).size
  metadata = check.stream_metadata(stream)
  sentinels = Bench.sentinel_links(stream).to_i
  Bench.emit(
    "same_stream_contention",
    level,
    Bench.summarize(latencies, elapsed, errors).merge(
      tombstones: tombstones,
      history: history,
      sentinel_links: sentinels,
      tombstoned: metadata.tombstoned?,
      tombstoned_without_sentinel: metadata.tombstoned? && sentinels != 1,
    ),
  )
end

LEVELS.each do |level|
  next unless SCENARIOS.include?("background")
  %w[background_only background_with_admin].each do |mode|
    Bench.reset_schema
    repo = Bench.repository
    level.times { |index| Bench.append(repo, Bench.stream("hot-#{index}"), 5) }
    ActiveRecord::Base.connection_pool.disconnect!
    stop_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + BACKGROUND_SECONDS

    admin =
      if mode == "background_with_admin"
        Thread.new do
          Bench.run_threads(level) do |index, latencies, errors|
            repository = Bench.repository
            counter = 0
            while Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop_at
              stream = Bench.stream("admin-#{level}-#{index}-#{counter}")
              counter += 1
              Bench.append(repository, stream, 1)
              Bench.timed(latencies, errors) do
                if counter.odd?
                  repository.delete_stream(stream)
                else
                  repository.append_stream_metadata(
                    Bench.metadata_record("StreamTombstoned", stream),
                    stream,
                    RubyEventStore::ExpectedVersion.any,
                  )
                end
              end
            end
          end
        end
      end

    append_latencies = Queue.new
    read_latencies = Queue.new
    latencies, elapsed, errors =
      Bench.run_threads(level) do |index, latencies, errors|
        repository = Bench.repository
        stream = Bench.stream("hot-#{index}")
        specification = Bench.specification(repository)
        while Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop_at
          Bench.timed(latencies, errors) do
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            repository.append_to_stream([Bench.event], stream, RubyEventStore::ExpectedVersion.auto)
            append_latencies << ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0)
          end
          Bench.timed(latencies, errors) do
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            repository.read(specification.stream(stream.name).limit(10).result).to_a
            read_latencies << ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0)
          end
        end
      end
    admin_result = admin&.value
    appends = []
    appends << append_latencies.pop until append_latencies.empty?
    reads = []
    reads << read_latencies.pop until read_latencies.empty?
    payload = Bench.summarize(latencies, elapsed, errors)
    payload[:append] = {
      ops: appends.size,
      throughput_ops_s: elapsed.positive? ? (appends.size / elapsed).round(2) : nil,
      p50_ms: Bench.percentile(appends, 0.50)&.round(3),
      p95_ms: Bench.percentile(appends, 0.95)&.round(3),
      p99_ms: Bench.percentile(appends, 0.99)&.round(3),
    }
    payload[:read] = {
      ops: reads.size,
      throughput_ops_s: elapsed.positive? ? (reads.size / elapsed).round(2) : nil,
      p50_ms: Bench.percentile(reads, 0.50)&.round(3),
      p95_ms: Bench.percentile(reads, 0.95)&.round(3),
      p99_ms: Bench.percentile(reads, 0.99)&.round(3),
    }
    if admin_result
      admin_latencies, _admin_elapsed, admin_errors = admin_result
      payload[:admin_ops] = admin_latencies.size
      payload[:admin_errors] = admin_errors.size
      payload[:admin_deadlocks] = admin_errors.count("deadlock")
      payload[:admin_error_classes] = admin_errors.tally
      payload[:admin_p50_ms] = Bench.percentile(admin_latencies, 0.50)&.round(3)
      payload[:admin_p95_ms] = Bench.percentile(admin_latencies, 0.95)&.round(3)
      payload[:admin_p99_ms] = Bench.percentile(admin_latencies, 0.99)&.round(3)
    end
    Bench.emit(mode, level, payload)
  end
end

LEVELS.each do |level|
  next unless SCENARIOS.include?("scavenged_with_admin")
  Bench.reset_schema
  repo = Bench.repository
  streams = Array.new(level) { |index| Bench.stream("sweep-#{level}-#{index}") }
  streams.each do |stream|
    Bench.append(repo, stream, 3)
    repo.append_stream_metadata(
      Bench.metadata_record("StreamMetadataChanged", stream, "max_count" => 10, "max_age" => nil),
      stream,
      RubyEventStore::ExpectedVersion.any,
    )
  end
  ActiveRecord::Base.connection_pool.disconnect!

  latencies, elapsed, errors =
    Bench.run_threads(level * 2) do |index, latencies, errors|
      repository = Bench.repository
      client = RubyEventStore::StreamMetadataAwareRepository.new(repository)
      stream = streams[index % level]
      OPS.times do |offset|
        Bench.timed(latencies, errors) do
          if index < level
            repository.append_stream_metadata(
              Bench.metadata_record(
                "StreamScavenged",
                stream,
                "policy" => "links_only",
                "removed_links" => 1,
                "removed_events" => 0,
              ),
              stream,
              RubyEventStore::ExpectedVersion.any,
            )
          else
            case offset % 3
            when 0
              repository.append_stream_metadata(
                Bench.metadata_record("StreamTruncated", stream, "before_position" => 1),
                stream,
                RubyEventStore::ExpectedVersion.any,
              )
            when 1
              repository.append_stream_metadata(
                Bench.metadata_record("StreamMetadataChanged", stream, "max_count" => 8, "max_age" => nil),
                stream,
                RubyEventStore::ExpectedVersion.any,
              )
            else
              client.tombstone_stream(stream, expected_version: RubyEventStore::ExpectedVersion.any)
            end
          end
        end
      end
    end

  check = Bench.repository
  invariants =
    streams.map do |stream|
      tombstones =
        check.read(Bench.specification(check).stream("$$#{stream.name}").result).count do |record|
          record.event_type.end_with?("StreamTombstoned")
        end
      metadata = check.stream_metadata(stream)
      sentinels = Bench.sentinel_links(stream).to_i
      {
        stream: stream.name,
        tombstones: tombstones,
        sentinel_links: sentinels,
        tombstoned: metadata.tombstoned?,
        tombstoned_without_sentinel: metadata.tombstoned? && sentinels != 1,
      }
    end
  Bench.emit(
    "scavenged_with_admin",
    level,
    Bench.summarize(latencies, elapsed, errors).merge(
      streams: invariants.size,
      tombstones_max: invariants.map { |row| row[:tombstones] }.max,
      tombstoned_without_sentinel: invariants.count { |row| row[:tombstoned_without_sentinel] },
    ),
  )
end
