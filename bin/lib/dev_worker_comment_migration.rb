# frozen_string_literal: true

require "ripper"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  # Recognize only a new, reversible column comment. Never load migration code
  # to decide whether it is safe to run alongside the serving workers.
  class DevWorkerCommentMigration
    PATH = %r{\Adb/migrate/(\d{14})_[a-z0-9_]+\.rb\z}
    SCHEMA = "db/schema.rb"

    def initialize(git)
      @git = git
    end

    def version(from, target, paths)
      return unless paths.size == 2 && paths.include?(SCHEMA)

      path = (paths - [ SCHEMA ]).first
      match = PATH.match(path)
      return unless match

      changes = @git.call("diff", "--name-status", "--no-renames", "-z", from, target, "--", "db").split("\0")
      return unless changes == [ "A", path, "M", SCHEMA ]

      comments = migration_comments(@git.call("show", "#{target}:#{path}"))
      return unless comments

      before = @git.call("show", "#{from}:#{SCHEMA}")
      after = @git.call("show", "#{target}:#{SCHEMA}")
      match[1] if matching_schema?(before, after, *comments)
    end

    private

    def migration_comments(source)
      case Ripper.sexp(source)
      in [ :program, [ [ :class, [ :const_ref, [ :@const, _, _ ] ],
                         [ :aref, [ :const_path_ref, [ :var_ref, [ :@const, "ActiveRecord", _ ] ], [ :@const, "Migration", _ ] ],
                          [ :args_add_block, [ [ :@float, "8.1", _ ] ], false ] ],
                         [ :bodystmt, statements, nil, nil, nil ] ] ] ]
        constants = {}
        methods = {}
        statements.each do |statement|
          case statement
          in [ :assign, [ :var_field, [ :@const, name, _ ] ], value ]
            return if constants.key?(name) || !name.match?(/\A[A-Z_]+\z/)

            constants[name] = literal(value)
            return unless constants[name]
          in [ :def, [ :@ident, name, _ ], [ :params, nil, nil, nil, nil, nil, nil, nil ],
               [ :bodystmt, [ [ :command, [ :@ident, "change_column_comment", _ ],
                                [ :args_add_block, [ [ :symbol_literal, [ :symbol, [ :@ident, table, _ ] ] ],
                                                     [ :symbol_literal, [ :symbol, [ :@ident, column, _ ] ] ], comment ], false ] ] ],
                 nil, nil, nil ] ]
            return if methods.key?(name)

            text = case comment
            in [ :var_ref, [ :@const, key, _ ] ] then constants[key]
            else literal(comment)
            end
            return unless text

            methods[name] = [ table, column, text ]
          else
            return
          end
        end
        return unless methods.keys.sort == %w[down up] && methods["up"].first(2) == methods["down"].first(2)

        [ *methods["up"].first(2), methods["down"].last, methods["up"].last ]
      else
        nil
      end
    end

    def literal(node)
      case node
      in [ :string_literal, [ :string_content, [ :@tstring_content, value, _ ] ] ]
        value unless value.match?(/[\\\r\n]/)
      in [ :string_concat, left, right ]
        first = literal(left)
        last = literal(right)
        first + last if first && last
      else
        nil
      end
    end

    def matching_schema?(before, after, table, column, old_comment, new_comment)
      return false if old_comment == new_comment

      # The schema version can advance independently of the column comment.
      version = /^ActiveRecord::Schema\[8\.1\]\.define\(version: [\d_]+\) do$/
      return false unless before.match?(version) && after.match?(version)

      lines = before.sub(version, "").lines
      table_start = lines.index { |line| line.start_with?(%(  create_table "#{table}")) }
      return false unless table_start

      index = lines.each_index.find do |i|
        i > table_start && lines[i].match?(/\A    t\.\w+ "#{Regexp.escape(column)}", /)
      end
      return false unless index && lines[(table_start + 1)...index].none? { |line| line.strip == "end" }

      suffix = ", comment: #{old_comment.dump}\n"
      return false unless lines[index].end_with?(suffix)

      lines[index] = lines[index].delete_suffix(suffix) + ", comment: #{new_comment.dump}\n"
      lines.join == after.sub(version, "")
    end
  end
end
