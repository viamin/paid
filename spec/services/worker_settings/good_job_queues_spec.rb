# frozen_string_literal: true

require "rails_helper"

# @spec RAILS-CONTROL-PLANE-046
RSpec.describe WorkerSettings::GoodJobQueues do
  let(:minimum) do
    "within_5_seconds:1;within_30_seconds:1;within_5_minutes:1;within_1_hour:1;shadow_evaluation:1"
  end

  describe ".normalize" do
    it "serves every latency class and the isolated evaluation queue" do
      expect(described_class.normalize("within_30_seconds:2")).to eq(
        "within_30_seconds:2;within_5_seconds:1;within_5_minutes:1;within_1_hour:1;shadow_evaluation:1"
      )
    end

    it "translates and combines historical pool allocations" do
      expect(described_class.normalize("default:2;maintenance:1;metrics:1;knowledge:1;low_priority:1")).to eq(
        "within_30_seconds:2;within_5_minutes:2;within_1_hour:1;within_5_seconds:1;shadow_evaluation:1"
      )
    end

    it "is idempotent and raises zero allocations to their protected minimum" do
      allocation = described_class.normalize("within_5_seconds:0;shadow_evaluation:0;custom:0")
      expect(described_class.normalize(allocation)).to eq(allocation)
      expect(described_class.parse(allocation).values).to all(be >= 1)
    end

    it "leaves malformed settings for validation" do
      [ "", "invalid", "default:many" ].each do |value|
        expect(described_class.normalize(value)).to eq(value)
      end
    end
  end

  describe ".reconcile" do
    it "fits the approved seven-thread allocation without sharing latency pools" do
      expect(described_class.reconcile(described_class::DEFAULT_ALLOCATION, max_threads: 7))
        .to eq(described_class::DEFAULT_ALLOCATION)
    end

    it "trims slower pools before control or interactive capacity" do
      expect(described_class.reconcile(
        "within_5_seconds:2;within_30_seconds:2;within_5_minutes:3;within_1_hour:2;shadow_evaluation:1",
        max_threads: 7
      )).to eq("within_5_seconds:2;within_30_seconds:2;within_5_minutes:1;within_1_hour:1;shadow_evaluation:1")
    end

    it "protects one slot per class while honoring a five-thread ceiling" do
      expect(described_class.reconcile(described_class::DEFAULT_ALLOCATION, max_threads: 5)).to eq(minimum)
    end

    it "refuses a budget that cannot serve the protected pools" do
      expect { described_class.reconcile(described_class::DEFAULT_ALLOCATION, max_threads: 4) }
        .to raise_error(ArgumentError, /at least 5/)
    end

    it "normalizes historical settings within the actual budget" do
      result = described_class.reconcile("default:2;maintenance:1;metrics:1;knowledge:1;low_priority:1", max_threads: 7)
      expect(described_class.parse(result)).to eq(
        "within_5_seconds" => 1, "within_30_seconds" => 2, "within_5_minutes" => 2,
        "within_1_hour" => 1, "shadow_evaluation" => 1
      )
    end

    it "does not silently exceed the budget for an additional custom queue" do
      expect { described_class.reconcile("custom:1", max_threads: 5) }
        .to raise_error(ArgumentError, /at least 6/)
    end

    it "refuses malformed runtime settings instead of omitting protected pools" do
      expect { described_class.reconcile("invalid", max_threads: 7) }
        .to raise_error(ArgumentError, /Invalid GoodJob queue allocation/)
    end

    it "preserves explicitly configured interactive capacity when legacy names coexist" do
      result = described_class.reconcile("default:2;metrics:1;within_5_seconds:2", max_threads: 8)
      expect(described_class.parse(result)).to include("within_30_seconds" => 3, "within_5_seconds" => 2)
    end
  end

  describe ".parse" do
    it "accepts numeric latency names" do
      expect(described_class.parse("within_5_seconds:1")).to eq("within_5_seconds" => 1)
    end

    it "rejects malformed entries" do
      [ "default", "default:many", "default:-1", ":2", "default:2:3", "default:1;", "default:1;default:2" ].each do |value|
        expect(described_class.parse(value)).to be_nil
      end
    end
  end

  # @spec RAILS-CONTROL-PLANE-050
  describe ".with_legacy_aliases" do
    it "serves old producers in the existing pools without exposing interactive capacity" do
      filters = described_class.with_legacy_aliases(described_class::DEFAULT_ALLOCATION)

      expect(filters).to eq(
        "within_5_seconds:1;within_30_seconds,default,metrics:2;" \
        "within_5_minutes,maintenance,knowledge:2;within_1_hour,low_priority:1;shadow_evaluation:1"
      )
      expect(filters.split(";").size).to eq(5)
      expect(filters.split(";").sum { |entry| entry.split(":").last.to_i }).to eq(7)
    end

    it "keeps custom allocations and their thread counts unchanged" do
      expect(described_class.with_legacy_aliases("custom:2;within_30_seconds:3"))
        .to eq("custom:2;within_30_seconds,default,metrics:3")
    end
  end
end
