# frozen_string_literal: true

require "spec_helper"
require "active_support/all"
require "set"
require_relative "../../../app/services/issues/dependency_block"
require_relative "../../../app/services/issues/parse_dependencies"

RSpec.describe Issues::ParseDependencies, :no_db do
  def block(*lines)
    ([ Issues::DependencyBlock::START_MARKER ] + lines + [ Issues::DependencyBlock::END_MARKER ]).join("\n")
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "ignores dependency wording throughout unbounded prose and historical lists" do
    result = described_class.extract(body: "Depends on #41\n## Dependencies\n- Found during #42\n- #43")

    expect(result).to eq([ {}, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "reads only the block and not adjacent sequencing or acceptance prose" do
    body = "Depends on #41\n#{block('- Acceptance of #42')}\nBlocked by #43"

    expect(described_class.extract(body:)).to eq([ { 42 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-015
  it "retains explicit milestone intent without admitting references in a scope explanation" do
    body = block("- Implementation of #41 — service used by #99", "- Acceptance of #42", "- Deployment of Owner/Repo#43")

    expect(described_class.extract(body:)).to eq([ { 41 => false, 42 => false }, { [ "owner", "repo", 43 ] => true } ])
    expect(described_class.extract_requirements(body:).fetch(:local).fetch(41)).to include(
      milestone: "implementation", scope: "service used by #99"
    )
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "does not let an unbounded old comment add or remove declarations" do
    expect(described_class.extract(body: block("- Acceptance of #41"), comments: [ "Unblocked by #41; Depends on #42" ]))
      .to eq([ { 41 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-014
  it "applies trusted bounded comment additions and removals chronologically" do
    comments = [ block("- Remove dependency #41", "- Implementation of #42"), block("- Acceptance of #41") ]

    expect(described_class.extract(body: block("- Acceptance of #41"), comments:)).to eq([ { 42 => false, 41 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "treats an explicit empty block as an empty declaration set" do
    expect(described_class.extract(body: block)).to eq([ {}, {} ])
    expect(described_class.extract(body: block("- Acceptance of #41"), comments: [ block ])).to eq([ {}, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "ignores complete block examples inside fenced or indented code" do
    body = "```markdown\n#{block('- Acceptance of #41')}\n```\n    #{Issues::DependencyBlock::START_MARKER}\n    - Acceptance of #42\n    #{Issues::DependencyBlock::END_MARKER}\n"

    expect(described_class.extract(body:)).to eq([ {}, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "rejects an unmatched start instead of parsing a partial dependency set" do
    expect { described_class.extract(body: "#{Issues::DependencyBlock::START_MARKER}\n- Acceptance of #41") }
      .to raise_error(Issues::DependencyBlock::Invalid, /end marker/)
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "rejects duplicate and nested authoritative blocks" do
    expect { described_class.extract(body: "#{block('- Acceptance of #41')}\n#{block('- Acceptance of #42')}") }
      .to raise_error(Issues::DependencyBlock::Invalid, /exactly one/)
    expect { described_class.extract(body: "#{Issues::DependencyBlock::START_MARKER}\n#{block('- Acceptance of #41')}") }
      .to raise_error(Issues::DependencyBlock::Invalid, /exactly one/)
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "rejects discovery context and reverse edges inside a dependency block" do
    expect { described_class.extract(body: block("- Found during #41")) }.to raise_error(Issues::DependencyBlock::Invalid)
    expect { described_class.extract(body: block("- Blocks #41")) }.to raise_error(Issues::DependencyBlock::Invalid)
  end

  # @spec DEPENDENCY-DECLARATIONS-006, DEPENDENCY-DECLARATIONS-014
  it "folds correctly indented reference continuations" do
    expect(described_class.extract(body: block("- Implementation of #41,\n  #42"))).to eq([ { 41 => false, 42 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "accepts trailing whitespace on a declaration list item" do
    expect(described_class.extract(body: block("- Acceptance of #41 "))).to eq([ { 41 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-003, DEPENDENCY-DECLARATIONS-015
  it "keeps deployment requirements until an explicit removal and re-add" do
    comments = [ block("- Acceptance of #41"), block("- Remove dependency #41", "- Implementation of #42") ]

    expect(described_class.extract(body: block("- Deployment of #41"), comments:)).to eq([ { 42 => false }, {} ])
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  it "does not accept an indented code line as the closing marker" do
    body = "#{Issues::DependencyBlock::START_MARKER}\n- Acceptance of #41\n    #{Issues::DependencyBlock::END_MARKER}"

    expect { described_class.extract(body:) }.to raise_error(Issues::DependencyBlock::Invalid)
  end

  # @spec DEPENDENCY-DECLARATIONS-015
  it "does not weaken a duplicate acceptance declaration to implementation" do
    result = described_class.extract_requirements(body: block("- Acceptance of #41", "- Implementation of #41"))

    expect(result.fetch(:local).fetch(41).fetch(:milestone)).to eq("acceptance")
  end

  # @spec DEPENDENCY-DECLARATIONS-014
  [ "<!--paid:dependencies:start-->", "<!-- PAID:DEPENDENCIES:START -->", "<!-- paid:dependencies start -->" ].each do |marker|
    it "rejects the malformed marker #{marker.inspect} instead of treating it as no dependencies" do
      expect { described_class.extract(body: "#{marker}\n- Acceptance of #41") }
        .to raise_error(Issues::DependencyBlock::Invalid, /marker/)
    end
  end
end
