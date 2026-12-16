# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require "fileutils"
require_relative "../../../scripts/lib/rspec_impact"
require_relative "../../../scripts/lib/rspec_impact/audited_input_readers"

RSpec.describe Paid::RspecImpact::AuditedInputReaders, :no_db do
  let(:repository_root) { File.expand_path("../../..", __dir__) }
  let(:policy) do
    Paid::RspecImpact::Policy.new(JSON.parse(File.read(File.join(repository_root, ".github/test-impact-policy.json"))))
  end

  # @spec TEST-SUITE-057
  it "finds no unreviewed readers of audited inputs in the repository" do
    expect(described_class.offenders(root: repository_root, policy: policy)).to eq([])
  end

  describe "reader detection" do
    let(:root) { Dir.mktmpdir("audited-input-readers") }
    let(:fixture_policy) do
      Paid::RspecImpact::Policy.new(policy.data.merge("always_run" => [ "spec/config/**/*_spec.rb", "spec/requests/reviewed_spec.rb" ]))
    end

    after { FileUtils.remove_entry(root) }

    def write(path, content)
      absolute = File.join(root, path)
      FileUtils.mkdir_p(File.dirname(absolute))
      File.write(absolute, content)
    end

    def offenders = described_class.offenders(root: root, policy: fixture_policy)

    # @spec TEST-SUITE-057
    it "treats any read of a non-documentation audited input as a reader, including data extensions" do
      write("app/services/version.rb", "JSON.parse(Rails.root.join(\"package.json\").read)\n")

      expect(offenders).to eq([ "app/services/version.rb" ])
    end

    {
      "repository-root read" => 'Rails.root.join("docs/rdrs/guide.md").read',
      "split repository-root join" => "Rails.root.join(\n  \"docs\", \"guides\", \"setup.md\"\n).read",
      "glob" => 'Dir.glob(Rails.root.join("docs/rdrs/apple-worker-*.md"))',
      "relative read" => 'File.read("docs/PRODUCTION_CONFIG.md")',
      "relative directory glob" => 'Dir["docs/**/*"]',
      "expanded relative path" => 'File.read(File.expand_path("../../docs/guide.md", __dir__))',
      "repository-root glob" => 'Rails.root.glob("docs/rdrs/*.md")',
      "pathname glob" => 'Pathname.glob("docs/rdrs/*.md")',
      "pathname division" => '(Rails.root / "docs/guide.md").read',
      "pathname from repository root" => 'Pathname.new(Rails.root).join("docs/guide.md").read',
      "binary repository read" => 'IO.binread("docs/guide.md")',
      "joined repository root" => 'File.read(File.join(Rails.root, "docs", "guide.md"))',
      "interpolated repository root" => 'File.read("#{Rails.root}/docs/guide.md")',
      "development container" => 'JSON.parse(Rails.root.join(".devcontainer/devcontainer.json").read)',
      "workflow directory" => 'Dir.glob(Rails.root.join(".github/workflows/*.yml"))',
      "split workflow join" => 'YAML.load_file(Rails.root.join(".github", "workflows", "codeql.yml"))',
      "package manifest" => 'JSON.parse(File.read("package.json"))',
      "lockfile" => 'Rails.root.join("yarn.lock").read',
      "template source" => 'Rails.root.join("app/views/items/show.html.erb").read'
    }.each do |description, source|
      # @spec TEST-SUITE-057
      it "reports an unreviewed spec reader: #{description}" do
        write("spec/requests/guide_spec.rb", "#{source}\n")

        expect(offenders).to eq([ "spec/requests/guide_spec.rb" ])
      end
    end

    # @spec TEST-SUITE-057
    it "reports runtime application, library and configuration readers even when reviewed specs exist" do
      write("app/services/guide.rb", "Rails.root.join(\"docs/guide.md\").read\n")
      write("lib/tasks/guide.rb", "File.read(\"docs/guide.md\")\n")
      write("config/initializers/guide.rb", "Dir.glob(\"docs/*.md\")\n")
      write("lib/tasks/guide.rake", "File.read(\"docs/guide.md\")\n")
      write("app/views/guides/show.html.erb", "<%= Rails.root.join(\"docs/guide.md\").read %>\n")

      expect(offenders).to eq([ "app/services/guide.rb", "app/views/guides/show.html.erb", "config/initializers/guide.rb",
        "lib/tasks/guide.rake", "lib/tasks/guide.rb" ])
    end

    # @spec TEST-SUITE-057
    it "accepts reviewed always-run readers, data-file readers and path-only mentions" do
      write("spec/config/docs_spec.rb", "Rails.root.join(\"docs/guide.md\").read\n")
      write("spec/requests/reviewed_spec.rb", "Dir.glob(Rails.root.join(\"docs/rdrs/*.md\"))\n")
      write("config/initializers/schema.rb", "Rails.root.join(\"docs/api/openapi.yaml\").to_s\n")
      write("app/services/corpus.rb", "Rails.root.join(\"docs/intent/corpus/manifest.yml\").read\n")
      write("app/services/runbook.rb", "RUNBOOK = \"docs/rdrs/runbook.md\"\n")
      write("app/services/manifest.rb", "Pathname.new(Rails.root).join(\"docs/intent/corpus/manifest.yml\").read\n")
      write("app/services/schema.rb", "IO.binread(\"docs/api/openapi.yaml\")\n")
      write("spec/models/run_spec.rb", "plan_docs = [ { \"name\" => \"docs/rdrs/RDR-051.md\" } ]\n")
      write("spec/services/workspace_spec.rb", "File.read(File.join(workspace_root, \"docs/new_file.md\"))\n")
      write("app/services/detect_services.rb", "File.read(File.join(repo_path, \"package.json\"))\n")
      write("spec/models/workflow_spec.rb", "path = \".github/workflows/ci.yml\"\n")
      write("scripts/lib/reader.rb", "File.read(\"docs/guide.md\")\n")

      expect(offenders).to eq([])
    end
  end
end
