# frozen_string_literal: true

require "digest"
require "prism"
require "set"

module Riptide
  # Static structure of one version of a Ruby file: what every line belongs
  # to, which methods and constants it defines, and which constants each
  # line references.
  class Source
    # +kind+ is one of :method_header, :method_body, :block_body, :constant,
    # :declaration, :top or :data. +owner+ is the enclosing class or module,
    # +name+ the method or constant, +line+ where its statement starts and
    # +block+ where a block body's block starts. +head+ is a statement with
    # its block bodies blanked, and a block body's +parent+ is its
    # statement's unit. Units keep no syntax tree, so a cached Source stays
    # small.
    Unit = Struct.new(:kind, :owner, :name, :line, :block, :head, :parent, keyword_init: true)

    # +header+ and +body+ are line ranges. +text+ is a digest of the
    # definition's lines without comments or blank lines, and +slot+ says
    # which class-level line it comes after, so a method reordered without
    # crossing one, like a `private` or an `alias_method` naming it, can be
    # told apart from one that changed. A method defined in a block has no
    # slot. One in a concern's included or prepended block lands in each
    # class that includes the concern, ahead of anything that class defined
    # before including it, so it's marked +includers+.
    Method = Struct.new(:name, :owner, :header, :body, :text, :slot, :includers, keyword_init: true)

    # A constant read: the lexical nesting it was read in, innermost last,
    # the path segments, and whether it started with ::. A +dynamic+ read,
    # like `self.class::LIMIT` or `const_get(:LIMIT)`, only knows its last
    # segment.
    Reference = Struct.new(:nesting, :segments, :absolute, :dynamic, keyword_init: true)

    CONSTANT_LOOKUPS = %i[const_get const_defined? const_source_location].freeze

    attr_reader :methods, :constants

    # nil when +text+ doesn't parse.
    def self.parse(text)
      result = Prism.parse(text)
      result.success? ? new(text, result) : nil
    end

    def initialize(text, result)
      @units = {}
      @methods = {}
      @constants = {}
      @computed = Set.new
      @declared = Hash.new { |h, k| h[k] = Set.new }
      @aliases = {}
      @block_starts = Hash.new { |h, k| h[k] = [] }
      @definitions = Hash.new(0)
      @bodies = Hash.new(0)
      @lines = text.lines
      @references = Hash.new { |h, k| h[k] = [] }
      @spans = {}
      @significant = significant_lines(text, result)
      @statements = {}
      @lone_defs = Set.new

      walk_program(result.value)
      collect_statements(result.value)
      collect_references(result.value, [])
      magic_comments(result)
      @lines = nil
      @spans = nil
    end

    # The top-level statements of the body of a method or block that starts
    # at +line+, as line ranges, or nil. A block's call counts too, since a
    # test named across lines reports where its block starts.
    def statements_at(line) = @statements[line]

    # nil for blank lines, comments and anything outside every unit.
    def unit_at(line)
      @significant.include?(line) ? @units[line] : nil
    end

    # Keys of the blocks that start on +line+, which is where Ruby reports a
    # block being entered.
    def blocks_starting_at(line)
      @block_starts.fetch(line, [])
    end

    # Every name a class, module or constant defined here could have at
    # runtime. A compact `class Billing::Card` inside `module Admin` is
    # Admin::Billing::Card if Admin::Billing exists and Billing::Card if it
    # doesn't, so both count.
    def names_for(name)
      @aliases.each_with_object([name]) do |(full, short), names|
        names << name.sub(full, short) if name == full || name.start_with?("#{full}::")
      end.uniq
    end

    def references_at(line)
      @references.fetch(line, [])
    end

    # Whether +line+ starts a def and has no other code on it, so running
    # it only defines the method.
    def defines_only?(line)
      @lone_defs.include?(line)
    end

    # Whether +name+ is defined once here. When it's defined twice the last
    # one wins, so reordering them changes which one runs.
    def defined_once?(name)
      @definitions[name] == 1
    end

    # Whether a class-level statement in +owner+ names +method+, the way
    # `attr_accessor :status` or `delegate :total` define one without a def.
    def declares?(owner, method)
      @declared.key?(owner) && @declared[owner].include?(method)
    end

    # Whether a constant's value came from running code, like
    # `LIMIT = Calc.base * 2`, rather than a literal.
    def computed?(name)
      @computed.include?(name)
    end

    # The statement's source with every block body blanked out, so a
    # one-line `scope :x, -> { ... }` can tell a changed lambda from a
    # changed declaration.
    def self.head_of(statement)
      text = statement.slice.b
      offset = statement.location.start_offset
      # Prism's offsets are bytes, so the cutting is too.
      block_bodies(statement).sort_by { |b| -b.location.start_offset }.each do |body|
        text.bytesplice(body.location.start_offset - offset, body.location.length, "")
      end
      text
    end

    def self.block_bodies(node)
      node.compact_child_nodes.flat_map do |child|
        if (child.is_a?(Prism::BlockNode) || child.is_a?(Prism::LambdaNode)) && child.body
          [child.body]
        else
          block_bodies(child)
        end
      end
    end

    private

    IGNORED_TOKENS = %i[COMMENT NEWLINE IGNORED_NEWLINE EMBDOC_BEGIN EMBDOC_LINE EMBDOC_END EOF].freeze

    # Lines carrying at least one real token. Heredoc content counts, a
    # comment or blank line outside a string doesn't, and everything after
    # __END__ is data the file can read.
    def significant_lines(text, result)
      lines = Set.new
      Prism.lex(text).value.each do |token, _state|
        next if IGNORED_TOKENS.include?(token.type)

        location = token.location
        if token.type == :__END__
          (location.start_line..text.count("\n") + 1).each { |line| lines << line; @units[line] = Unit.new(kind: :data) }
          break
        end
        last = location.end_column.zero? && location.end_line > location.start_line ? location.end_line - 1 : location.end_line
        (location.start_line..last).each do |line|
          lines << line
          first, final = @spans[line]
          @spans[line] = [[first, location.start_offset].compact.min, [final, location.end_offset].compact.max]
        end
      end
      lines
    end

    def mark(range, unit)
      range.each { |line| @units[line] = unit unless @units[line]&.kind == :data }
    end

    # `# frozen_string_literal: true` and its kind change how the whole file
    # runs, so they're data, not comments.
    def magic_comments(result)
      result.magic_comments.each do |comment|
        line = comment.key_loc.start_line
        @significant << line
        @units[line] = Unit.new(kind: :data)
      end
    end

    # A node's lines, including the body of any heredoc it opens: Prism
    # ends `TEXT = <<~T` on its first line.
    def lines_of(node)
      node.location.start_line..last_line(node)
    end

    def last_line(node)
      own = node.respond_to?(:closing_loc) && node.closing_loc && node.respond_to?(:heredoc?) && node.heredoc? ? node.closing_loc.start_line : node.location.end_line
      node.compact_child_nodes.map { |child| last_line(child) }.push(own).max
    end

    def walk_program(program)
      slots(program.statements.body, "Object").each do |statement, slot|
        case statement
        when Prism::ClassNode, Prism::ModuleNode then walk_namespace(statement, nil)
        when Prism::DefNode then define_method(statement, "Object", statement, slot: slot)
        when ->(node) { defines_through_call?(node) }
          statement.arguments.arguments.grep(Prism::DefNode).each { |node| define_method(node, "Object", statement, slot: slot) }
        # A literal top-level constant is read like any other. One whose
        # value ran code stays top-level, since that code ran at boot.
        when Prism::ConstantWriteNode
          literal?(statement.value) ? define_constant(statement, nil, statement.name.to_s) : top(statement)
        else
          top(statement)
        end
      end
    end

    def collect_statements(node)
      body = case node
             when Prism::DefNode then node.body
             when Prism::BlockNode then node.body
             end
      if body
        body = body.statements if body.is_a?(Prism::BeginNode)
        nodes = body.is_a?(Prism::StatementsNode) ? body.body : [body]
        ranges = nodes.compact.map { |statement| (statement.location.start_line..last_line(statement)) }
        @statements[node.location.start_line] ||= ranges unless ranges.empty?
      end
      if node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode)
        collect_statements(node.block)
        @statements[node.location.start_line] ||= @statements[node.block.location.start_line]
      end
      node.compact_child_nodes.each { |child| collect_statements(child) unless node.is_a?(Prism::CallNode) && child.equal?(node.block) }
    end

    def top(statement)
      unit = statement_unit(:top, nil, nil, statement)
      mark(lines_of(statement), unit)
      walk_blocks(statement, nil, parent: unit)
    end

    # No constant read and no call into the app's code. A method called on
    # a literal, like `%w[a b].freeze`, runs Ruby's own code.
    def literal?(node)
      case node
      when Prism::ConstantReadNode, Prism::ConstantPathNode then false
      when Prism::CallNode then !node.receiver.nil? && node.block.nil? && node.compact_child_nodes.all? { |child| literal?(child) }
      else node.compact_child_nodes.all? { |child| literal?(child) }
      end
    end

    # The header runs to the end of the superclass, which can take more than
    # a line, like `Struct.new(` with its members below.
    def walk_namespace(node, outer)
      name = namespace_name(outer, node)
      start = node.location.start_line
      header_end = [node.constant_path, (node.superclass if node.is_a?(Prism::ClassNode))].compact.map { |part| part.location.end_line }.max
      mark(start..header_end, Unit.new(kind: :declaration, owner: name, line: start))
      walk_body(node.body, name)
    end

    # `class ::Widget` is Widget wherever it's written.
    def namespace_name(outer, node)
      path = node.constant_path.slice
      return path.delete_prefix("::") if path.start_with?("::") || outer.nil?

      name = "#{outer}::#{path}"
      @aliases[name] = path if path.include?("::")
      name
    end

    def walk_body(body, owner, singleton: false)
      statements = body.is_a?(Prism::StatementsNode) ? body.body : [body].compact
      slots(statements, singleton ? "#{owner}." : owner).each { |statement, slot| walk_statement(statement, owner, singleton: singleton, slot: slot) }
    end

    # Pairs each statement in a body with the class-level line it comes
    # after: which body of +owner+ this is, that line's digest, and which of
    # the lines with that digest it is. Methods don't count as lines here,
    # since reordering them changes nothing. The first method after a line
    # gets a slot to itself, since a line like `sig` or `desc` applies to
    # whichever method comes next.
    def slots(statements, owner)
      body = @bodies[owner] += 1
      seen = Hash.new(0)
      slot = [body]
      statements.map do |statement|
        if statement.is_a?(Prism::DefNode) || defines_through_call?(statement)
          pair = [statement, slot]
          slot = slot.take(3) + [:after]
        else
          digest = Digest::SHA1.hexdigest(statement.slice)
          slot = [body, digest, seen[digest] += 1]
          pair = [statement, slot]
        end
        pair
      end
    end

    def walk_statement(statement, owner, singleton: false, slot: nil)
      case statement
      when Prism::ClassNode, Prism::ModuleNode
        walk_namespace(statement, owner)
      when Prism::SingletonClassNode
        mark(statement.location.start_line..statement.location.start_line, Unit.new(kind: :declaration, owner: owner, line: statement.location.start_line))
        walk_body(statement.body, owner, singleton: true)
      when Prism::DefNode
        define_method(statement, owner, statement, singleton: singleton, slot: slot)
      when ->(node) { defines_through_call?(node) }
        # `private def charge` and `memoize def total` define a method too.
        statement.arguments.arguments.grep(Prism::DefNode).each { |node| define_method(node, owner, statement, singleton: singleton, slot: slot) }
      when Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode, Prism::ConstantOperatorWriteNode
        define_constant(statement, owner, [owner, statement.name].compact.join("::"))
      when Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode, Prism::ConstantPathAndWriteNode, Prism::ConstantPathOperatorWriteNode
        define_constant(statement, owner, [owner, statement.target.slice.delete_prefix("::")].compact.join("::"))
      when ->(node) { node.is_a?(Prism::MultiWriteNode) && constant_targets(node).any? }
        define_constant(statement, owner, constant_targets(statement).map { |target| [owner, target.slice.delete_prefix("::")].compact.join("::") })
      else
        unit = statement_unit(:declaration, owner, nil, statement)
        mark(lines_of(statement), unit)
        walk_blocks(statement, owner, parent: unit)
        declared(statement, owner)
        nested_constants(statement, owner)
      end
    end

    def constant_targets(node)
      (node.lefts + [node.rest&.expression].compact + node.rights).grep(Prism::ConstantTargetNode) +
        (node.lefts + node.rights).grep(Prism::ConstantPathTargetNode)
    end

    def declared(statement, owner)
      return unless statement.is_a?(Prism::CallNode) && statement.receiver.nil?

      statement.arguments&.arguments&.each do |argument|
        next unless argument.is_a?(Prism::SymbolNode) || argument.is_a?(Prism::StringNode)

        name = argument.unescaped
        @declared[owner].merge([name, "#{name}=", "#{name}?"])
      end
    end

    # A constant assigned inside a class-level `if` or `begin` is still a
    # constant.
    def nested_constants(node, owner)
      node.compact_child_nodes.each do |child|
        case child
        when Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::BlockNode, Prism::LambdaNode then next
        when Prism::ConstantWriteNode then define_constant(child, owner, [owner, child.name].compact.join("::"))
        else nested_constants(child, owner)
        end
      end
    end

    def concern_block?(call, block, name)
      call.is_a?(Prism::CallNode) && call.name == name && call.receiver.nil? && call.block.equal?(block)
    end

    def defines_through_call?(node)
      node.is_a?(Prism::CallNode) && node.receiver.nil? && node.block.nil? && node.arguments&.arguments&.grep(Prism::DefNode)&.any?
    end

    # +names+ is one name, or several for `LO, HI = 1, 9`, which share a
    # unit since a change to the line can't say which one it touched.
    def define_constant(statement, owner, names)
      Array(names).each do |name|
        @constants[name] = lines_of(statement)
        @computed << name if statement.respond_to?(:value) && !literal?(statement.value)
      end
      unit = statement_unit(:constant, owner, names, statement)
      mark(lines_of(statement), unit)
      walk_blocks(statement, owner, parent: unit, constant: Array(names).first)
    end

    # +within+ is the module the method lands in, when that isn't +owner+,
    # the class whose file it's in.
    def define_method(node, owner, statement, singleton: false, slot: nil, within: owner, includers: false)
      singleton ||= node.receiver.is_a?(Prism::SelfNode)
      name = "#{within}#{singleton ? "." : "#"}#{node.name}"
      header_end = (node.rparen_loc || node.parameters&.location || node.name_loc).end_line
      header = node.location.start_line..header_end
      body = (header_end + 1)..node.location.end_line

      @definitions[name] += 1
      @methods[name] = Method.new(name: name, owner: owner, header: header, body: body, text: digest_of(lines_of(statement)), slot: slot, includers: includers)
      line = statement.location.start_line
      mark(header, Unit.new(kind: :method_header, owner: owner, name: name, line: line))
      mark(body, Unit.new(kind: :method_body, owner: owner, name: name, line: line))
      @lone_defs << node.location.start_line if alone?(node.location.start_line, statement)
    end

    # Whether every token on +line+ is part of +statement+, the def or the
    # call wrapping it, like `private def charge`.
    def alone?(line, statement)
      first, final = @spans[line]
      first >= statement.location.start_offset && final <= statement.location.end_offset
    end

    def digest_of(lines)
      Digest::SHA1.hexdigest(lines.select { |line| @significant.include?(line) }.map { |line| @lines[line - 1] }.join)
    end

    def statement_unit(kind, owner, name, statement)
      head = Source.block_bodies(statement).empty? ? nil : Source.head_of(statement)
      Unit.new(kind: kind, owner: owner, name: name, line: statement.location.start_line, head: head)
    end

    # Block bodies inside a class-level statement. Methods and classes
    # defined in one, like Struct.new(...) do def x; end end, keep their
    # own kind.
    def walk_blocks(node, owner, parent:, constant: nil)
      node.compact_child_nodes.each do |child|
        unless (child.is_a?(Prism::BlockNode) || child.is_a?(Prism::LambdaNode)) && child.body
          walk_blocks(child, owner, parent: parent, constant: constant)
          next
        end

        block = child.location.start_line
        @block_starts[block] << block unless @block_starts[block].include?(block)
        mark(lines_of(child.body), Unit.new(kind: :block_body, owner: owner, line: parent.line, block: block, parent: parent))
        statements = child.body.is_a?(Prism::StatementsNode) ? child.body.body : [child.body]
        # A concern's class_methods block defines its methods in the
        # concern's ClassMethods, which every includer extends.
        within = concern_block?(node, child, :class_methods) ? "#{owner}::ClassMethods" : constant || owner
        includers = concern_block?(node, child, :included) || concern_block?(node, child, :prepended)
        statements.each do |inner|
          case inner
          when Prism::DefNode then define_method(inner, constant || owner, inner, within: within, includers: includers)
          when ->(node) { defines_through_call?(node) }
            inner.arguments.arguments.grep(Prism::DefNode).each { |node| define_method(node, constant || owner, inner, within: within, includers: includers) }
          when Prism::ClassNode, Prism::ModuleNode then walk_namespace(inner, owner)
          else walk_blocks(inner, owner, parent: parent, constant: constant)
          end
        end
      end
    end

    def collect_references(node, nesting)
      case node
      when Prism::ClassNode, Prism::ModuleNode
        collect_references(node.superclass, nesting) if node.is_a?(Prism::ClassNode) && node.superclass
        name = namespace_name(nesting.last, node)
        inner = nesting + names_for(name).reverse
        collect_references(node.body, inner) if node.body
        return
      when Prism::ConstantReadNode
        record_reference(node, nesting, [node.name.to_s], absolute: false)
        return
      when Prism::ConstantPathNode
        parts = begin
          node.full_name_parts.map(&:to_s)
        rescue Prism::ConstantPathNode::DynamicPartsInConstantPathError
          nil
        end
        if parts
          absolute = parts.first.empty?
          record_reference(node, nesting, absolute ? parts.drop(1) : parts, absolute: absolute)
          return
        end
        record_reference(node, nesting, [node.name.to_s], absolute: false, dynamic: true)
      when Prism::CallNode
        name = CONSTANT_LOOKUPS.include?(node.name) && node.arguments&.arguments&.first
        if name.is_a?(Prism::SymbolNode) || name.is_a?(Prism::StringNode)
          record_reference(node, nesting, [name.unescaped.split("::").last], absolute: false, dynamic: true)
        end
      end
      node.compact_child_nodes.each { |child| collect_references(child, nesting) }
    end

    def record_reference(node, nesting, segments, absolute:, dynamic: false)
      @references[node.location.start_line] << Reference.new(nesting: nesting, segments: segments, absolute: absolute, dynamic: dynamic)
    end
  end
end
