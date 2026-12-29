# frozen_string_literal: true

require "rails_helper"

# @spec MODEL-EVIDENCE-005
# @spec MODEL-EVIDENCE-006
# @spec MODEL-EVIDENCE-007
# @spec MODEL-EVIDENCE-008
RSpec.describe ModelEvidence::Lookup do
  let(:as_of) { Time.utc(2026, 12, 28) }

  describe "alias resolution" do
    it "resolves an alias to its dated target and reports the redirect" do
      target = create(:llm_model, model_id: "google/gemini-helium", provider: "google")
      create(:llm_model_alias, alias_name: "gemini-helium", effective_from: as_of - 30.days, llm_model: target)

      result = described_class.call(model_id: "gemini-helium", as_of: as_of, route: "openrouter")

      expect(result.resolved_model).to eq(target)
      expect(result.alias_redirect).to be(true)
      expect(result.flags).to include(:alias_redirect)
    end

    it "flags a stale estimate when the alias target changes after the as-of time" do
      target = create(:llm_model, model_id: "google/gemini-helium", provider: "google")
      successor = create(:llm_model, model_id: "google/gemini-helium-2", provider: "google")
      create(:llm_model_alias, alias_name: "gemini-helium", effective_from: as_of - 30.days, llm_model: target)
      create(:llm_model_alias, alias_name: "gemini-helium", effective_from: as_of + 1.day, llm_model: successor)

      result = described_class.call(model_id: "gemini-helium", as_of: as_of, route: "openrouter")

      expect(result.resolved_model).to eq(target)
      expect(result.alias_changed).to be(true)
      expect(result.flags).to include(:alias_changed)
    end

    it "does not flag an alias change when a later row keeps the same target" do
      target = create(:llm_model, model_id: "google/gemini-helium", provider: "google")
      create(:llm_model_alias, alias_name: "gemini-helium", effective_from: as_of - 30.days, llm_model: target)
      create(:llm_model_alias, alias_name: "gemini-helium", effective_from: as_of + 1.day, llm_model: target)

      result = described_class.call(model_id: "gemini-helium", as_of: as_of, route: "openrouter")

      expect(result.resolved_model).to eq(target)
      expect(result.alias_changed).to be(false)
      expect(result.flags).not_to include(:alias_changed)
    end

    it "resolves a plain catalog model id without an alias" do
      model = create(:llm_model, model_id: "gpt-5.6-terra", provider: "openai")

      result = described_class.call(model_id: "gpt-5.6-terra", as_of: as_of, route: "openrouter")

      expect(result.resolved_model).to eq(model)
      expect(result.alias_row).to be_nil
      expect(result.alias_redirect).to be(false)
    end

    it "reports an unknown model without raising" do
      result = described_class.call(model_id: "no/such-model", as_of: as_of, route: "openrouter")

      expect(result.model_unknown?).to be(true)
      expect(result.resolved_model).to be_nil
      expect(result.route_price("openrouter").status).to eq("unavailable")
      expect(result.flags).to include(:model_unknown)
    end
  end

  describe "price verification" do
    it "reports unavailable when no price row exists for the route" do
      create(:llm_model, model_id: "openai/unpriced", provider: "openai")

      result = described_class.call(model_id: "openai/unpriced", as_of: as_of, route: "openrouter")

      expect(result.route_price("openrouter").status).to eq("unavailable")
      expect(result.route_price("openrouter").zero_cost?).to be(false)
      expect(result.flags).to include(:unavailable_price)
    end

    it "reports expired when only an expired row exists" do
      model = create(:llm_model, model_id: "openai/expired-price", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 10.days, expires_at: as_of - 2.days, input_price: 1, output_price: 5)

      result = described_class.call(model_id: "openai/expired-price", as_of: as_of, route: "openrouter")

      expect(result.route_price("openrouter").status).to eq("expired")
      expect(result.flags).to include(:expired_price)
    end

    it "reports incomplete with the missing components and never treats them as zero" do
      model = create(:llm_model, model_id: "openai/partial-price", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, input_price: nil, cached_input_price: nil, output_price: 5)

      evidence = described_class.call(model_id: "openai/partial-price", as_of: as_of, route: "openrouter").route_price("openrouter")

      expect(evidence.status).to eq("incomplete")
      expect(evidence.missing_components).to contain_exactly(:input_price, :cached_input_price)
      expect(evidence.zero_cost?).to be(false)
    end

    it "reports a cached-input-only gap as missing without making the row incomplete" do
      model = create(:llm_model, model_id: "openai/no-cache-price", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, input_price: 1, cached_input_price: nil, output_price: 5)

      evidence = described_class.call(model_id: "openai/no-cache-price", as_of: as_of, route: "openrouter").route_price("openrouter")

      expect(evidence.status).to eq("available")
      expect(evidence.missing_components).to eq([ :cached_input_price ])
      expect(evidence.flags).to include(:cached_input_price_missing)
    end

    it "treats an explicit zero as zero cost" do
      model = create(:llm_model, model_id: "openai/zero-priced", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, input_price: 0, cached_input_price: 0, output_price: 0)

      evidence = described_class.call(model_id: "openai/zero-priced", as_of: as_of, route: "openrouter").route_price("openrouter")

      expect(evidence.zero_cost?).to be(true)
    end

    it "treats a free route as zero cost through its billing kind" do
      model = create(:llm_model, model_id: "deepseek/free-route", provider: "deepseek")
      create(:llm_model_price, :free, llm_model: model, observed_at: as_of - 1.day, cached_input_price: nil)

      evidence = described_class.call(model_id: "deepseek/free-route", as_of: as_of, route: "openrouter").route_price("openrouter")

      expect(evidence.status).to eq("available")
      expect(evidence.free?).to be(true)
      expect(evidence.zero_cost?).to be(true)
      expect(evidence.flags).to include(:free_route)
    end

    it "does not treat a cached-input charge as zero cost" do
      model = create(:llm_model, model_id: "openai/cached-input-charge", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, input_price: 0, cached_input_price: 1, output_price: 0)

      evidence = described_class.call(model_id: "openai/cached-input-charge", as_of: as_of, route: "openrouter").route_price("openrouter")

      expect(evidence.zero_cost?).to be(false)
    end

    it "keeps an operator-pinned price selected over a newer scheduled observation" do
      model = create(:llm_model, model_id: "openai/operator-pinned", provider: "openai")
      create(:llm_model_price, :operator_pinned, :retention_restricted, llm_model: model,
        observed_at: as_of - 2.days, input_price: 3.0, cached_input_price: nil, output_price: 12.0)
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, input_price: 1.5, output_price: 7.5)

      evidence = described_class.call(model_id: "openai/operator-pinned", as_of: as_of, route: "openrouter").route_price("openrouter")

      expect(evidence.row).to have_attributes(input_price: 3.0, operator_override: true, retention_restriction: "zero_data_retention")
    end

    it "returns evidence for every route when no route is requested" do
      model = create(:llm_model, model_id: "openai/multi-route", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, route: "openrouter")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, route: "direct")

      result = described_class.call(model_id: "openai/multi-route", as_of: as_of)

      expect(result.prices.keys).to contain_exactly("openrouter", "direct", "subscription")
      expect(result.route_price("subscription").status).to eq("unavailable")
    end
  end

  describe "subscription routes" do
    it "reports quota usage and potential overage separately, never an API rate" do
      model = create(:llm_model, model_id: "openai/subscription-model", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, route: "openrouter", input_price: 1.5, output_price: 6)
      create(:llm_model_price, :subscription_quota, llm_model: model, observed_at: as_of - 2.days)
      create(:llm_model_price, :overage, llm_model: model, observed_at: as_of - 1.day, input_price: 2, output_price: 8)

      result = described_class.call(model_id: "openai/subscription-model", as_of: as_of, route: "subscription")
      evidence = result.route_price("subscription")

      expect(evidence.status).to eq("available")
      expect(evidence.row.billing_kind).to eq("subscription_quota")
      expect(evidence.row.input_price).to be_nil
      expect(evidence.potential_overage_row.output_price).to eq(8)
      expect(evidence.zero_cost?).to be(false)
      expect(evidence.flags).to include(:potential_overage)
    end

    it "reports an unavailable subscription route when only an API rate exists" do
      model = create(:llm_model, model_id: "openai/api-only", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, route: "openrouter", input_price: 1.5, output_price: 6)

      result = described_class.call(model_id: "openai/api-only", as_of: as_of, route: "subscription")

      evidence = result.route_price("subscription")
      expect(evidence.status).to eq("unavailable")
      expect(evidence.row).to be_nil
      expect(evidence.zero_cost?).to be(false)
    end

    it "excludes expired overage evidence from a valid subscription quota" do
      model = create(:llm_model, model_id: "openai/expired-overage", provider: "openai")
      create(:llm_model_price, :subscription_quota, llm_model: model, observed_at: as_of - 2.days)
      create(:llm_model_price, :overage, llm_model: model, observed_at: as_of - 1.day, expires_at: as_of - 1.hour, input_price: 2, output_price: 8)

      evidence = described_class.call(model_id: "openai/expired-overage", as_of: as_of, route: "subscription").route_price("subscription")

      expect(evidence.status).to eq("available")
      expect(evidence.potential_overage_row).to be_nil
      expect(evidence.flags).not_to include(:potential_overage)
    end
  end

  describe "benchmark verification" do
    it "reports conflicting benchmark versions instead of silently picking one" do
      model = create(:llm_model, model_id: "google/conflicted", provider: "google")
      create(:model_benchmark_result, llm_model: model, benchmark_version: "4.1", effort: "high", score: 58.6)
      create(:model_benchmark_result, llm_model: model, benchmark_version: "4.2", effort: "high", score: 61.0)

      result = described_class.call(model_id: "google/conflicted", as_of: as_of, effort: "high", route: "openrouter")

      expect(result.benchmark.rows.size).to eq(2)
      expect(result.benchmark.conflicting_versions).to be(true)
      expect(result.flags).to include(:benchmark_conflict)
    end

    it "does not report a conflict for distinct benchmarks carrying their own versions" do
      model = create(:llm_model, model_id: "google/multi-benchmark", provider: "google")
      create(:model_benchmark_result, llm_model: model, effort: "high", score: 58.6)
      create(:model_benchmark_result, llm_model: model, benchmark_name: "SWE-bench Verified",
        benchmark_version: "1.0", effort: "high", score: 61.0)

      result = described_class.call(model_id: "google/multi-benchmark", as_of: as_of, effort: "high", route: "openrouter")

      expect(result.benchmark.rows.size).to eq(2)
      expect(result.benchmark.conflicting_versions).to be(false)
      expect(result.flags).not_to include(:benchmark_conflict)
    end

    it "reports unreviewed imports" do
      model = create(:llm_model, model_id: "google/unreviewed", provider: "google")
      create(:model_benchmark_result, :unreviewed, llm_model: model, effort: "high")

      result = described_class.call(model_id: "google/unreviewed", as_of: as_of, effort: "high", route: "openrouter")

      expect(result.benchmark.unreviewed).to be(true)
      expect(result.flags).to include(:benchmark_unreviewed)
    end

    it "reports unreviewed evidence when it is mixed with reviewed results" do
      model = create(:llm_model, model_id: "google/mixed-review-status", provider: "google")
      create(:model_benchmark_result, llm_model: model, effort: "high")
      create(:model_benchmark_result, :unreviewed, llm_model: model, effort: "high", source: "unreviewed_import")

      result = described_class.call(model_id: "google/mixed-review-status", as_of: as_of, effort: "high", route: "openrouter")

      expect(result.benchmark.unreviewed).to be(true)
      expect(result.flags).to include(:benchmark_unreviewed)
    end

    it "reports stale imports beyond the staleness window" do
      model = create(:llm_model, model_id: "google/stale-bench", provider: "google")
      create(:model_benchmark_result, llm_model: model, effort: "high", evaluated_at: as_of - 120.days)

      result = described_class.call(model_id: "google/stale-bench", as_of: as_of, effort: "high", route: "openrouter")

      expect(result.benchmark.stale).to be(true)
      expect(result.flags).to include(:benchmark_stale)
    end

    it "keeps supporting effort that the model and harness contract both allow" do
      model = create(:llm_model, model_id: "google/helium", provider: "google",
        metadata: { "supports_reasoning" => true, "reasoning_effort_values" => %w[medium high] })
      create(:model_benchmark_result, llm_model: model, effort: "high", score: 58.6)

      result = described_class.call(model_id: "google/helium", as_of: as_of, effort: "high",
        route: "openrouter", supported_efforts: %w[high medium])

      expect(result.benchmark.effort_status).to eq("supported")
    end

    it "reports a high-effort score as unsupported when the model cannot accept that effort" do
      model = create(:llm_model, model_id: "google/helium", provider: "google",
        metadata: { "supports_reasoning" => true, "reasoning_effort_values" => %w[medium] })
      create(:model_benchmark_result, llm_model: model, effort: "high", score: 58.6)

      result = described_class.call(model_id: "google/helium", as_of: as_of, effort: "high", route: "openrouter")

      expect(result.benchmark.effort_status).to eq("unsupported")
      expect(result.flags).to include(:effort_unsupported)
    end

    it "prefers the caller's harness-derived supported efforts over the catalog declaration" do
      model = create(:llm_model, model_id: "google/helium", provider: "google",
        metadata: { "supports_reasoning" => true, "reasoning_effort_values" => %w[medium high] })
      create(:model_benchmark_result, llm_model: model, effort: "high", score: 58.6)

      result = described_class.call(model_id: "google/helium", as_of: as_of, effort: "high",
        route: "openrouter", supported_efforts: %w[low medium])

      expect(result.benchmark.effort_status).to eq("unsupported")
    end

    it "reports unverified effort when neither the catalog nor the caller can confirm it" do
      model = create(:llm_model, model_id: "google/unknown-efforts", provider: "google")
      create(:model_benchmark_result, llm_model: model, effort: "high", score: 42.0)

      result = described_class.call(model_id: "google/unknown-efforts", as_of: as_of, effort: "high", route: "openrouter")

      expect(result.benchmark.effort_status).to eq("unverified")
      expect(result.flags).to include(:effort_unverified)
    end

    it "leaves effort unspecified when no effort was requested" do
      model = create(:llm_model, model_id: "google/no-effort-requested", provider: "google")
      create(:model_benchmark_result, llm_model: model, effort: "high")

      result = described_class.call(model_id: "google/no-effort-requested", as_of: as_of, route: "openrouter")

      expect(result.benchmark.effort_status).to eq("unspecified")
      expect(result.flags).not_to include(:effort_unsupported)
    end
  end

  describe "fingerprinting and estimate invalidation" do
    it "changes the fingerprint when the alias target changes" do
      old_target = create(:llm_model, model_id: "google/gemini-helium", provider: "google")
      new_target = create(:llm_model, model_id: "google/gemini-helium-2", provider: "google")
      create(:llm_model_alias, alias_name: "gemini-helium", effective_from: as_of - 30.days, llm_model: old_target)

      before = described_class.call(model_id: "gemini-helium", as_of: as_of, route: "openrouter").fingerprint
      create(:llm_model_alias, alias_name: "gemini-helium", effective_from: as_of - 1.day, llm_model: new_target)
      after = described_class.call(model_id: "gemini-helium", as_of: as_of, route: "openrouter").fingerprint

      expect(after).not_to eq(before)
    end

    it "keeps the fingerprint stable across lookups at different times when the evidence is unchanged" do
      model = create(:llm_model, model_id: "openai/stable-evidence", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 2.days, input_price: 1, output_price: 5)
      create(:model_benchmark_result, llm_model: model, effort: "high", score: 42.0)

      morning = described_class.call(model_id: "openai/stable-evidence", as_of: as_of - 12.hours, effort: "high",
        route: "openrouter").fingerprint
      evening = described_class.call(model_id: "openai/stable-evidence", as_of: as_of + 12.hours, effort: "high",
        route: "openrouter").fingerprint

      expect(evening).to eq(morning)
    end

    it "changes the fingerprint when an observed rate changes" do
      model = create(:llm_model, model_id: "openai/rate-change", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 2.days, input_price: 1, output_price: 5)

      before = described_class.call(model_id: "openai/rate-change", as_of: as_of, route: "openrouter").fingerprint
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, input_price: 2, output_price: 10)
      after = described_class.call(model_id: "openai/rate-change", as_of: as_of, route: "openrouter").fingerprint

      expect(after).not_to eq(before)
    end

    it "changes the fingerprint when the requested effort changes" do
      model = create(:llm_model, model_id: "google/helium", provider: "google")
      create(:model_benchmark_result, llm_model: model, effort: "high", score: 58.6)
      create(:model_benchmark_result, :medium_effort, llm_model: model)

      high = described_class.call(model_id: "google/helium", as_of: as_of, effort: "high", route: "openrouter").fingerprint
      medium = described_class.call(model_id: "google/helium", as_of: as_of, effort: "medium", route: "openrouter").fingerprint

      expect(high).not_to eq(medium)
    end

    it "keeps reproducing the same evidence at a historical as-of time after newer evidence arrives" do
      historical_as_of = as_of - 3.hours
      model = create(:llm_model, model_id: "openai/historical", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 10.days, input_price: 1, output_price: 5)
      create(:model_benchmark_result, llm_model: model, effort: "high", score: 42.0, evaluated_at: as_of - 10.days)

      historical = described_class.call(model_id: "openai/historical", as_of: historical_as_of, effort: "high", route: "openrouter")

      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.hour, input_price: 2, output_price: 10)
      create(:model_benchmark_result, llm_model: model, effort: "high", score: 50.0, benchmark_version: "4.2", evaluated_at: as_of - 1.hour)

      replayed = described_class.call(model_id: "openai/historical", as_of: historical_as_of, effort: "high", route: "openrouter")

      expect(replayed.fingerprint).to eq(historical.fingerprint)
      expect(replayed.route_price("openrouter").row.input_price).to eq(1)
      expect(replayed.benchmark.rows.map(&:score)).to contain_exactly(42.0)
    end
  end

  describe "external calls and bounded reads" do
    it "makes no external calls" do
      model = create(:llm_model, model_id: "openai/no-network", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, input_price: 1, output_price: 5)

      allow(FreeModels::Client).to receive(:call).and_raise("the lookup must not fetch anything")
      allow(AgentHarness).to receive(:send_message).and_raise("the lookup must not call the harness")

      expect { described_class.call(model_id: "openai/no-network", as_of: as_of, route: "openrouter") }.not_to raise_error
    end

    it "reads only the requested model's evidence" do
      model = create(:llm_model, model_id: "openai/requested", provider: "openai")
      other = create(:llm_model, model_id: "openai/other", provider: "openai")
      create(:llm_model_price, llm_model: model, observed_at: as_of - 1.day, input_price: 1, output_price: 5)
      create(:llm_model_price, llm_model: other, observed_at: as_of - 1.day, input_price: 2, output_price: 10)
      create(:model_benchmark_result, llm_model: other, effort: "high")

      result = described_class.call(model_id: "openai/requested", as_of: as_of, effort: "high", route: "openrouter")

      expect(result.route_price("openrouter").row.llm_model).to eq(model)
      expect(result.benchmark.rows).to be_empty
      expect(result.fingerprint).not_to include("openai/other")
    end
  end
end
