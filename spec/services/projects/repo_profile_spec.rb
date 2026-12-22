# frozen_string_literal: true

require "rails_helper"

RSpec.describe Projects::RepoProfile do
  describe ".normalize" do
    it "normalizes persisted repo profile values" do
      profile = described_class.normalize(
        {
          "languages" => [ " Ruby ", "typescript", "ruby" ],
          "test_languages" => [ "TypeScript" ],
          "framework" => "Next.js",
          "marker_files" => [ "Gemfile", "Gemfile" ]
        }
      )

      expect(profile).to eq(
        "languages" => %w[ruby typescript],
        "test_languages" => %w[typescript],
        "framework" => "nextjs",
        "marker_files" => %w[Gemfile]
      )
    end

    it "falls back to the project primary language when none are persisted" do
      profile = described_class.normalize({}, primary_language: "Elixir")

      expect(profile["languages"]).to eq(%w[elixir])
      expect(profile["test_languages"]).to eq(%w[elixir])
    end

    it "retains a configured RDR discovery convention" do
      profile = described_class.normalize({
        "rdr_convention" => { "directory" => "architecture/decisions", "file_pattern" => "ADR-*.md" }
      })

      expect(profile["rdr_convention"]).to eq(
        "directory" => "architecture/decisions", "file_pattern" => "ADR-*.md"
      )
    end
  end

  describe ".relevant_change?" do # @spec PROJECT-READINESS-014
    it "treats a scan-metadata-only refresh as unchanged" do
      profile = { "languages" => %w[elixir], "detected_at" => "2026-11-01T00:00:00Z" }
      refreshed = profile.merge("detected_at" => "2026-11-02T00:00:00Z")

      expect(described_class.relevant_change?(profile, refreshed)).to be(false)
    end

    it "detects changes to repository-describing fields" do
      profile = { "languages" => %w[elixir], "detected_at" => "2026-11-01T00:00:00Z" }
      changed = profile.merge("languages" => %w[elixir ruby])

      expect(described_class.relevant_change?(profile, changed)).to be(true)
    end
  end
end
