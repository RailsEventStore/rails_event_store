# frozen_string_literal: true

require "spec_helper"

module RubyEventStore
  ::RSpec.describe "stream metadata expected_version documentation" do
    let(:page_path) do
      File.expand_path("../../railseventstore.org/docs/core-concepts/stream-deletion-and-retention.md", __dir__)
    end

    specify "describes expected_version of metadata operations as the version of the stream being described" do
      skip "the site is not part of the gem" unless File.exist?(page_path)
      page = File.read(page_path)

      expect(page).to include("version of the stream being described")
      expect(page).not_to include("not to the version of the stream being described")
      expect(page).not_to include("version of the stream's own history of metadata changes")
    end
  end
end
