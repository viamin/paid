# frozen_string_literal: true

Rails.application.config.to_prepare do
  # @spec KNOWLEDGE-018
  Knowledge::CollectorRunner.replace_registry!(
    "churn_hotspot" => Knowledge::Collectors::ChurnHotspotCollector,
    "language_stat" => Knowledge::Collectors::LanguageStatsCollector,
    "symbol_index" => Knowledge::Collectors::SymbolIndexCollector,
    "dependency" => Knowledge::Collectors::DependencyCollector,
    "config_key" => Knowledge::Collectors::ConfigKeyCollector,
    "project_conventions" => Knowledge::Collectors::ProjectConventionsCollector,
    "routes" => Knowledge::Collectors::RoutesCollector,
    "tree_sitter" => Knowledge::Collectors::TreeSitterCollector,
    "decision_record" => Knowledge::Collectors::DecisionRecordCollector,
    "okf" => Knowledge::Collectors::OkfCollector,
    "schema" => Knowledge::Collectors::SchemaCollector
  )
end
