# frozen_string_literal: true

require "etc"
require "json"
require "optparse"
require "pathname"
require "set"

# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-023
module EditorCache
  DOWNLOAD = /\A([a-z0-9][a-z0-9._-]*\.[a-z0-9._-]+)-(\d+\.\d+\.\d+)(-(?:linux|alpine|darwin|win32|web)(?:-[a-z0-9]+)*)?(?:\.vsix)?\z/i
  EXTENSION = /\A[a-z0-9][a-z0-9._-]*\.\w[\w.-]*-\d+\.\d+\.\d+[\w.-]*\z/i
  SERVER = /\A[0-9a-f]{40}\z/
  DAY = 86_400

  module_function

  def obsolete(entries, protected_paths, now, min_age_days = 7, versions = {})
    ranked = entries.reject(&:symlink?).sort_by { |path| versions.fetch(path) { path.mtime } }
    ranked.reverse.drop(2).select do |path|
      !protected_paths.include?(path.realpath) && now - path.mtime > min_age_days * DAY
    end
  end

  def owner
    Etc.getpwuid(Integer(ENV.fetch("SUDO_UID", Process.uid)))
  end

  # Container root cannot inspect all editor processes. Restore the original
  # effective IDs before touching any root-owned cache entry.
  def process_references(proc_root = Pathname("/proc"))
    uid = Process::Sys.geteuid
    gid = Process::Sys.getegid
    user = owner
    if uid.zero?
      Process::Sys.setegid(user.gid)
      Process::Sys.seteuid(user.uid)
    end
    references = []
    incomplete = false
    proc_root.children.each do |process|
      next unless process.basename.to_s.match?(/\A\d+\z/)

      references << File.binread(process / "cmdline")
      next unless process.stat.uid == user.uid

      incomplete = true unless inspect_process(process, references)
    rescue Errno::ENOENT, Errno::ESRCH
      next
    rescue Errno::EACCES, Errno::EPERM
      incomplete = true
    end
    [ references.join("\n"), incomplete ]
  ensure
    if uid&.zero?
      Process::Sys.seteuid(uid)
      Process::Sys.setegid(gid)
    end
  end

  def inspect_process(process, references)
    complete = true
    begin
      references << File.binread(process / "maps")
    rescue Errno::EACCES, Errno::EPERM
      complete = false
    end
    links = [ process / "exe", process / "cwd" ]
    begin
      links.concat(Dir.children(process / "fd").map { |name| process / "fd" / name })
    rescue Errno::EACCES, Errno::EPERM
      complete = false
    end
    links.each do |link|
      references << File.readlink(link).b
    rescue Errno::ENOENT, Errno::ESRCH
      next # A descriptor may close while it is being inspected.
    rescue Errno::EACCES, Errno::EPERM
      complete = false
    end
    complete
  end

  def obsolete_extensions(root)
    directory = root / "extensions"
    obsolete = directory / ".obsolete"
    registry = directory / "extensions.json"
    return Set.new if [ directory, obsolete, registry ].any?(&:symlink?)

    marked = JSON.parse(obsolete.read)
    registered = JSON.parse(registry.read)
    return Set.new unless marked.is_a?(Hash) && registered.is_a?(Array)
    return Set.new unless registered.all? { |entry| entry.is_a?(Hash) && entry["relativeLocation"].is_a?(String) }

    retained = registered.map { |entry| entry.fetch("relativeLocation") }.to_set
    marked.filter_map do |name, value|
      next unless value == true && !retained.include?(name) && EXTENSION.match?(name)

      path = directory / name
      path if !path.symlink? && path.directory?
    end.to_set
  rescue SystemCallError, JSON::ParserError
    Set.new
  end

  def protected_paths(home)
    removable = obsolete_extensions(home)
    [ home / "bin", home / "extensions" ].each_with_object(Set.new) do |directory, protected|
      next unless directory.directory?

      directory.children.each do |path|
        protected << path.realpath unless removable.include?(path)
      rescue Errno::ENOENT
        next # Broken links have no installed target.
      end
    end
  end

  def installed?(home, path)
    (home / "extensions" / path.basename.to_s.delete_suffix(".vsix")).exist?
  end

  def candidates(root, home, min_age_days = 7)
    protected = protected_paths(home)
    groups = Hash.new { |hash, key| hash[key] = [] }
    versions = {}
    cache = root / "extensionsCache"
    if cache.directory?
      cache.children.each do |path|
        match = DOWNLOAD.match(path.basename.to_s)
        next unless match && !path.symlink? && path.file?

        groups[[ :extension, match[1].downcase, match[3] ]] << path
        versions[path] = match[2].split(".").map(&:to_i)
        protected << path.realpath if installed?(home, path)
      end
    end
    server_root = root / "bin"
    if server_root.directory?
      server_root.children.each do |architecture|
        next if architecture.symlink? || !architecture.directory?

        groups[[ :server, architecture.basename ]] = architecture.children.select do |path|
          SERVER.match?(path.basename.to_s) && !path.symlink? && path.directory?
        end
      end
    end
    now = Time.now
    downloads = groups.values.flat_map { |entries| obsolete(entries, protected, now, min_age_days, versions) }
    downloads + obsolete_extensions(root).select { |path| now - path.mtime > min_age_days * DAY }.sort
  end

  # Resolve children through the open directory, even if a parent is renamed.
  # NOFOLLOW prevents an entry swapped for a symlink from redirecting traversal.
  def with_directory(path)
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |directory|
      raise Errno::ENOTDIR, path.to_s unless directory.stat.directory?

      yield Pathname("/proc/self/fd/#{directory.fileno}")
    end
  end

  def remove_tree(path)
    with_directory(path) do |directory|
      directory.children.each do |child|
        child.lstat.directory? ? remove_tree(child) : child.unlink
      end
    end
    path.rmdir
  end

  def remove_entry(path, expected = nil)
    # Walk from the filesystem root so an intermediate directory replaced by
    # a symlink cannot redirect a privileged cleanup outside its cache.
    with_parent(path.expand_path.dirname) do |parent|
      entry = parent / path.basename
      current = entry.lstat
      return if expected && [ current.dev, current.ino, current.mtime ] != [ expected.dev, expected.ino, expected.mtime ]

      if current.directory?
        remove_tree(entry)
      elsif current.file?
        entry.unlink
      end
    end
  end

  def with_parent(path, &block)
    return with_directory(path, &block) if path.root?

    with_parent(path.dirname) { |parent| with_directory(parent / path.basename, &block) }
  end

  def eligible?(path, root, home, min_age_days)
    return false if path.symlink? || !path.exist? || protected_paths(home).include?(path.realpath)
    return false if Time.now - path.mtime <= min_age_days * DAY
    return false if path.dirname == root / "extensionsCache" && installed?(home, path)
    return false if path.dirname == root / "extensions" && !obsolete_extensions(root).include?(path)

    true
  end

  def prune(root, home, apply: false, min_age_days: 7)
    return unless root.exist?

    [ root, root / "extensionsCache", root / "extensions", root / "bin" ].each do |directory|
      if directory.symlink? || (directory.exist? && directory.realpath != directory)
        raise "Refusing redirected cleanup directory: #{directory}"
      end
    end
    lock_path = root / ".prune-editor-cache.lock"
    File.open(lock_path, File::CREAT | File::WRONLY | File::NOFOLLOW, 0o600) do |lock|
      unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        puts "Editor cleanup already running; skipped"
        return
      end
      candidates(root, home, min_age_days).each do |path|
        expected = path.lstat
        references, incomplete = process_references
        if incomplete
          puts "Editor cleanup skipped; a process could not be completely inspected"
          return
        end
        next if references.include?(path.basename.to_s)
        next unless eligible?(path, root, home, min_age_days)

        puts "#{apply ? "Removing" : "Would remove"} #{path}"
        $stdout.flush
        remove_entry(path, expected) if apply
      rescue Errno::ENOENT
        next # Another editor cleanup may have removed the entry.
      end
    end
  end

  def prune_roots(root, home, apply: false, min_age_days: 7)
    [ root, home ].uniq.each { |directory| prune(directory, home, apply: apply, min_age_days: min_age_days) }
  end

  def main
    options = { apply: false, min_age_days: 7 }
    parser = OptionParser.new do |cli|
      cli.banner = "Prune old editor downloads and servers. Preview unless --apply is supplied."
      cli.on("--apply") { options[:apply] = true }
      cli.on("--min-age-days DAYS", Integer) { |days| options[:min_age_days] = days }
    end
    parser.parse!
    abort parser.to_s unless ARGV.empty?
    abort "--min-age-days must be nonnegative" if options[:min_age_days].negative?

    prune_roots(Pathname("/vscode/vscode-server"), Pathname(owner.dir) / ".vscode-server", **options)
  end
end

EditorCache.main if $PROGRAM_NAME == __FILE__
