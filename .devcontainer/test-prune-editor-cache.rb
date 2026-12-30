# frozen_string_literal: true

require "stringio"
require "open3"
require "tmpdir"
require_relative "prune-editor-cache"

# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-023
RSpec.describe EditorCache do
  before do
    @temporary = Pathname(Dir.mktmpdir)
    @root = @temporary / "shared"
    @home = @temporary / "home"
    (@root / "extensionsCache").mkpath
    (@home / "extensions").mkpath
  end

  after do
    @temporary.rmtree
  end

  def capture_output
    previous = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = previous
  end

  def age(path, days)
    time = Time.now - days * 86_400
    File.utime(time, time, path)
    path
  end

  def cache(name, days: 20, root: @root)
    path = root / "extensionsCache" / name
    path.dirname.mkpath
    path.write("")
    age(path, days)
  end

  def servers
    3.times.map do |index|
      path = @root / "bin/linux-arm64" / format("%040x", index)
      path.mkpath
      age(path, 20 - index)
    end
  end

  def installed_extension(days: 20)
    path = @home / "extensions/vendor.extension-1.0.0"
    path.mkdir
    (path.dirname / ".obsolete").write(JSON.generate(path.basename.to_s => true))
    (path.dirname / "extensions.json").write("[]")
    age(path, days)
  end

  def register(path)
    (path.dirname / "extensions.json").write(JSON.generate([ { relativeLocation: path.basename.to_s } ]))
  end

  def prune(root: @root, apply: true, references: [ "", false ])
    allow(EditorCache).to receive(:process_references) { references.respond_to?(:call) ? references.call : references }
    capture_output { EditorCache.prune(root, @home, apply: apply) }
  end

  it "numeric versions win over download timestamp" do
    old = cache("vendor.extension-1.0.2", days: 10)
    newer = cache("vendor.extension-1.0.9", days: 20)
    newest = cache("vendor.extension-1.0.10", days: 30)
    expect(EditorCache.candidates(@root, @home)).to eq([ old ])
    prune
    expect(old).not_to exist
    expect(newer).to exist
    expect(newest).to exist
  end

  it "both roots are cleaned" do
    paths = [ @root, @home ].map do |root|
      3.times.map { |i| cache("vendor.extension-1.0.#{i}", root: root) }
    end
    allow(EditorCache).to receive(:process_references).and_return([ "", false ])
    capture_output { EditorCache.prune_roots(@root, @home, apply: true) }
    paths.each do |old, newer, newest|
      expect(old).not_to exist
      expect(newer).to exist
      expect(newest).to exist
    end
  end

  it "duplicate root is processed once" do
    expect(EditorCache).to receive(:prune).once.with(@home, @home, apply: false, min_age_days: 7)
    EditorCache.prune_roots(@home, @home)
  end

  it "explicitly obsolete extension is removed" do
    old = installed_extension
    prune(root: @home)
    expect(old).not_to exist
  end

  it "registered obsolete extension is preserved" do
    old = installed_extension
    register(old)
    prune(root: @home)
    expect(old).to exist
  end

  it "live obsolete extension is preserved" do
    old = installed_extension
    prune(root: @home, references: [ (old / "bin/editor").to_s, false ])
    expect(old).to exist
  end

  it "invalid extension metadata preserves installed files" do
    old = installed_extension
    registry = old.dirname / "extensions.json"
    [ "invalid JSON", "{}", "[{}]", '[{"relativeLocation":null}]' ].each do |invalid|
      registry.write(invalid)
      prune(root: @home)
      expect(old).to exist
    end
  end

  it "recent obsolete extension is preserved" do
    old = installed_extension(days: 1)
    prune(root: @home)
    expect(old).to exist
  end

  it "extension registered during inspection is preserved" do
    old = installed_extension
    prune(root: @home, references: -> { register(old); [ "", false ] })
    expect(old).to exist
  end

  it "missing registry preserves installed files" do
    old = installed_extension
    (old.dirname / "extensions.json").unlink
    prune(root: @home)
    expect(old).to exist
  end

  it "platforms have separate retention" do
    %w[linux-arm64 linux-x64].each do |platform|
      2.times { |i| cache("vendor.extension-1.0.#{i}-#{platform}") }
    end
    expect(EditorCache.candidates(@root, @home)).to be_empty
  end

  it "vsix download is protected by installed directory" do
    3.times { |i| cache("vendor.extension-1.0.#{i}.vsix") }
    (@home / "extensions/vendor.extension-1.0.0").mkdir
    expect(EditorCache.candidates(@root, @home)).to be_empty
  end

  it "preview is non destructive and apply is idempotent" do
    oldest = servers.first
    expect(prune(apply: false)).to include("Would remove")
    expect(oldest).to exist
    prune
    expect(oldest).not_to exist
    prune
  end

  it "server cleanup without extension cache" do
    oldest = servers.first
    (@root / "extensionsCache").rmdir
    prune
    expect(oldest).not_to exist
  end

  it "linked server is preserved" do
    oldest = servers.first
    (@home / "bin").mkdir
    (@home / "bin/current").make_symlink(oldest)
    prune
    expect(oldest).to exist
  end

  it "actual executable is protected with disguised command line" do
    skip unless RUBY_PLATFORM.include?("linux")
    oldest = servers.first
    binary = oldest / "sleep"
    FileUtils.cp("/bin/sleep", binary)
    age(oldest, 20)
    pid = Process.spawn([ binary.to_s, "editor-test" ], "30")
    begin
      expect(EditorCache.process_references.first).to include(binary.to_s)
      capture_output { EditorCache.prune(@root, @home, apply: true) }
      expect(binary).to exist
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  it "lock contention skips cleanup" do
    oldest = servers.first
    (@root / ".prune-editor-cache.lock").open("w") do |lock|
      lock.flock(File::LOCK_EX)
      prune
    end
    expect(oldest).to exist
  end

  it "symlinked cache and lock are rejected" do
    external = @home / "external"
    external.mkdir
    directory = @root / "extensionsCache"
    directory.rmdir
    directory.make_symlink(external)
    expect { prune }.to raise_error(RuntimeError)
    directory.unlink
    directory.mkdir
    (@root / ".prune-editor-cache.lock").make_symlink(external / "file")
    expect { prune }.to raise_error(Errno::ELOOP)
    expect((external / "file")).not_to exist
  end

  it "directory removal never traverses child symlinks" do
    oldest = servers.first
    external = @home / "valuable-data"
    external.write("preserve me")
    (oldest / "link").make_symlink(external)
    EditorCache.remove_entry(oldest)
    expect(oldest).not_to exist
    expect(external.read).to eq("preserve me")
  end

  it "preserves a candidate modified after inspection" do
    candidate = cache("vendor.extension-1.0.0")
    expected = candidate.stat
    candidate.write("fresh download")
    EditorCache.remove_entry(candidate, expected)
    expect(candidate).to exist
  end

  it "preserves a replacement inode with the original timestamp" do # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-023
    candidate = cache("vendor.extension-1.0.0")
    expected = candidate.lstat
    replacement = candidate.dirname / "replacement"
    replacement.write("fresh download")
    File.utime(expected.atime, expected.mtime, replacement)
    replacement.rename(candidate)

    expect(candidate.lstat.ino).not_to eq(expected.ino)
    expect(candidate.mtime).to eq(expected.mtime)
    EditorCache.remove_entry(candidate, expected)
    expect(candidate.read).to eq("fresh download")
  end

  it "refuses an intermediate symlink introduced after server discovery" do
    candidate = servers.first
    expected = candidate.stat
    bin = @root / "bin"
    target = @home / "external"
    bin.rename(target)
    bin.make_symlink(target)
    expect { EditorCache.remove_entry(candidate, expected) }.to raise_error(Errno::ELOOP)
    expect(target / "linux-arm64" / candidate.basename).to exist
  end

  it "inspection failure aborts without deleting" do
    oldest = servers.first
    expect { prune(references: -> { raise "unreadable process" }) }.to raise_error(RuntimeError)
    expect(oldest).to exist
  end

  def fake_process
    process = @temporary / "proc/123"
    (process / "fd").mkpath
    (process / "cmdline").write("worker")
    (process / "maps").write("")
    (process / "exe").make_symlink("/bin/sh")
    (process / "cwd").make_symlink(@home)
    (process / "fd/2").make_symlink("/vscode/vscode-server/bin/retained-server")
    process
  end

  it "unreadable maps keeps other checks and prevents deletion" do
    oldest = servers.first
    process = fake_process
    read = File.method(:binread)
    restricted = ->(path) { raise Errno::EACCES if path == process / "maps"; read.call(path) }
    allow(File).to receive(:binread, &restricted)
    references, incomplete = EditorCache.process_references(process.dirname)
    expect(references).to include("worker")
    expect(references).to include("retained-server")
    expect(incomplete).to be(true)
    prune(references: [ references, incomplete ])
    expect(oldest).to exist
  end

  it "restricted descriptors prevent deletion" do
    oldest = servers.first
    process = fake_process
    children = Dir.method(:children)
    restricted = ->(path) { raise Errno::EACCES if path == process / "fd"; children.call(path) }
    allow(Dir).to receive(:children, &restricted)
    references = EditorCache.process_references(process.dirname)
    expect(references.last).to be(true)
    prune(references: references)
    expect(oldest).to exist
  end

  it "closed descriptor does not hide other open files" do
    process = fake_process
    closed_fd = process / "fd/1"
    closed_fd.make_symlink("/dev/null")
    readlink = File.method(:readlink)
    closed = ->(path) { raise Errno::ENOENT if path == closed_fd; readlink.call(path) }
    allow(File).to receive(:readlink, &closed)
    references, incomplete = EditorCache.process_references(process.dirname)
    expect(references).to include("retained-server")
    expect(incomplete).to be(false)
  end

  it "privileged inspection restores uid and gid on restricted proc" do
    process = fake_process
    changes = []
    sys = Process::Sys
    allow(sys).to receive(:geteuid).and_return(0)
    allow(sys).to receive(:getegid).and_return(0)
    allow(sys).to receive(:seteuid) { |id| changes << [ :uid, id ] }
    allow(sys).to receive(:setegid) { |id| changes << [ :gid, id ] }
    allow(File).to receive(:binread).and_raise(Errno::EACCES)
    expect(EditorCache.process_references(process.dirname).last).to be(true)
    owner = Etc.getpwuid(Integer(ENV.fetch("SUDO_UID", Process.uid)))
    expect(changes).to eq([ [ :gid, owner.gid ], [ :uid, owner.uid ], [ :uid, 0 ], [ :gid, 0 ] ])
  end

  it "startup continues after cleanup failure" do
    source = File.readlines(File.join(__dir__, "devcontainer.json"))
    command = JSON.parse(source.reject { |line| line.lstrip.start_with?("//") }.join).fetch("postStartCommand")
    expect(command).to include("timeout --kill-after=2s 15s ruby .devcontainer/prune-editor-cache.rb --apply")
    fake_bin = @home / "fake-bin"
    fake_bin.mkdir
    { "sudo" => "exit 124", "git" => "exit 0", "bash" => "echo startup-continued" }.each do |name, body|
      executable = fake_bin / name
      executable.write("#!/bin/sh\n#{body}\n")
      executable.chmod(0o755)
    end
    output, status = Open3.capture2e({ "PATH" => fake_bin.to_s }, "/bin/sh", "-c", command, chdir: @home)
    expect(status).to be_success, output
    expect(output).to include("WARNING: editor cache cleanup incomplete")
    expect(output).to include("startup-continued")
  end

  it "only versioned cache files are eligible" do
    files = 5.times.map { |index| cache("vendor.extension-1.0.#{index}") }
    cache("unknown-file")
    (@home / "extensions/vendor.extension-1.0.0").mkdir
    files[1].unlink
    files[1].make_symlink("/does-not-exist")
    expect(EditorCache.candidates(@root, @home)).to eq([ files[2] ])
  end

  it "recent newest linked and live assets are retained" do
    entries = 6.times.map do |index|
      path = @temporary / index.to_s
      path.mkdir
      age(path, 20 - index)
    end
    expect(EditorCache.obsolete(entries, entries.first(2).to_set, Time.now)).to eq([ entries[3], entries[2] ])
    age(entries[2], 0)
    expect(EditorCache.obsolete(entries, Set.new, Time.now)).not_to include(entries[2])
    link = @temporary / "link"
    link.make_symlink(entries[2])
    expect(EditorCache.obsolete([ link ], Set.new, Time.now)).to be_empty
  end
end
