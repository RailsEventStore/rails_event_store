# frozen_string_literal: true

require "spec_helper"
require "bundler"

module RubyEventStore
  module Scavenger
    ::RSpec.describe "the gemspec", db: false do
      let(:root) { File.expand_path("..", __dir__) }
      let(:gemspec) do
        Dir.chdir(root) { Gem::Specification.load("ruby_event_store-scavenger.gemspec") }
      end
      let(:released_without_feature) { %w[3.2.0 3.3.0] }

      def requirement_for(name)
        gemspec.dependencies.find { |dependency| dependency.name.eql?(name) }.requirement
      end

      def load_scavenger_against(version)
        script = <<~RUBY
          gem "ruby_event_store", "= #{version}"
          gem "ruby_event_store-active_record", "= #{version}"
          require "ruby_event_store"
          require "ruby_event_store/active_record"
          $LOAD_PATH.unshift #{File.join(root, "lib").inspect}
          require "ruby_event_store/scavenger"
          abort "missing StreamMetadataAwareRepository" unless defined?(RubyEventStore::StreamMetadataAwareRepository)
          abort "missing Scavenger::Plan" unless defined?(RubyEventStore::Scavenger::Plan)
          abort "missing ActiveRecord::ScavengeStrategy" unless defined?(RubyEventStore::ActiveRecord::ScavengeStrategy)
          RubyEventStore::ActiveRecord::ScavengeStrategy.new
          puts "ok"
        RUBY
        Bundler.with_unbundled_env do
          IO.popen([Gem.ruby, "-e", script], err: %i[child out], &:read)
        end
      end

      specify "does not allow released RubyEventStore versions that lack stream metadata and ScavengeStrategy" do
        released_without_feature.each do |version|
          expect(requirement_for("ruby_event_store").satisfied_by?(Gem::Version.new(version))).to eq(false),
          "ruby_event_store #{version} is allowed"
          active_record_allowed =
            requirement_for("ruby_event_store-active_record").satisfied_by?(Gem::Version.new(version))
          expect(active_record_allowed).to eq(false), "ruby_event_store-active_record #{version} is allowed"
        end
      end

      specify "loads against every released RubyEventStore version the gemspec allows" do
        released_without_feature.each do |version|
          next unless requirement_for("ruby_event_store").satisfied_by?(Gem::Version.new(version))
          next unless requirement_for("ruby_event_store-active_record").satisfied_by?(Gem::Version.new(version))

          output = load_scavenger_against(version)
          expect(output).to include("ok"), "scavenger failed to load against released #{version}:\n#{output}"
        end
      end
    end
  end
end
