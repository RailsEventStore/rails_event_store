# frozen_string_literal: true

require "spec_helper"
require "ruby_event_store"
require "ruby_event_store/spec/event_repository_lint"

module RubyEventStore
  module ActiveRecord
    ::RSpec.describe "ActiveRecord compatibility" do
      helper = SpecHelper.new
      around { |example| helper.run_lifecycle { example.run } }

      let(:repository) do
        EventRepository.new(serializer: ENV["DATA_TYPE"].to_s.start_with?("json") ? JSON : Serializers::YAML)
      end
      let(:specification) { Specification.new(SpecificationReader.new(repository, Mappers::Default.new)) }
      let(:stream) { Stream.new("stream") }
      let(:gemspec) do
        Gem::Specification.load(File.expand_path("../ruby_event_store-active_record.gemspec", __dir__))
      end
      let(:activerecord_requirement) do
        gemspec.dependencies.find { |dependency| dependency.name.eql?("activerecord") }.requirement
      end

      specify "reads a stream without the truncation migrations" do
        event = SRecord.new
        repository.append_to_stream([event], stream, ExpectedVersion.auto)

        expect(repository.read(specification.stream(stream.name).result).map(&:event_id)).to eq([event.event_id])
        expect(repository.count(specification.stream(stream.name).result)).to eq(1)
      end

      specify "gemspec requires an ActiveRecord that provides model.with_connection" do
        expect(::ActiveRecord::Base).to respond_to(:with_connection)

        %w[6.0.0 6.1.7 7.0.8 7.1.6].each do |version|
          expect(activerecord_requirement.satisfied_by?(Gem::Version.new(version))).to eq(false),
          "gemspec allows activerecord #{version}, which has no ActiveRecord::Base.with_connection"
        end
      end
    end
  end
end
