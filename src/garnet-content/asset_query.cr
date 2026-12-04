module Garnet::Content
  # A structured asset search, as asset browsers, the editor's MCP tools
  # and the CLI type it:
  #
  # ```text
  # kind:texture in:ui/icons -is:used crate
  # ```
  #
  # Terms are separated by spaces, all must hold, and a leading `-` negates
  # one. A bare word matches the asset path or logical ID, ignoring case.
  # Fields:
  #
  # * `kind:texture`: the asset kind;
  # * `ext:png`: the file extension;
  # * `in:ui/icons`: assets in that folder or below it;
  # * `id:hero`: logical IDs containing the text;
  # * `label:biome:coast`: assets with that label (ignoring case);
  # * `uses:hero` / `usedby:level`: assets that depend on, or that a given
  #   asset depends on, directly;
  # * `is:STATE`, where STATE is `used` (something depends on it), `named`
  #   (it has a logical ID), `failed` (its latest import failed), `stale`
  #   (its current artifact is not imported yet) or `missing` (it refers to
  #   something that isn't there).
  #
  # ```
  # query = Garnet::Content::AssetQuery.parse("kind:texture -is:used")
  # database.find(query) # => unused textures
  # ```
  struct AssetQuery
    # One condition: *field* is nil for a bare word.
    record Term, field : String?, value : String, negated : Bool = false

    FIELDS = {"kind", "ext", "in", "id", "label", "uses", "usedby", "is"}
    STATES = {"used", "named", "failed", "stale", "missing"}

    getter terms : Array(Term)

    def initialize(@terms : Array(Term) = [] of Term)
    end

    # Parses *text*. Raises `ArgumentError` for an unknown field or state,
    # or a field without a value.
    def self.parse(text : String) : self
      new(text.split.map { |word| term(word) })
    end

    private def self.term(word : String) : Term
      negated = word.starts_with?('-') && word.size > 1
      word = word[1..] if negated
      colon = word.index(':') || return Term.new(nil, word, negated)
      field = word[0, colon].downcase
      unless FIELDS.includes?(field)
        return Term.new(nil, word, negated) unless colon > 0 && field.each_char.all?(&.ascii_letter?)
        raise ArgumentError.new("Unknown search field #{word[0, colon]}:; use one of #{FIELDS.join(", ")}")
      end
      value = word[(colon + 1)..]
      raise ArgumentError.new("Search field #{field}: needs a value") if value.empty?
      return Term.new(field, value, negated) unless field == "is"
      state = value.downcase
      raise ArgumentError.new("Unknown asset state is:#{value}; use one of #{STATES.join(", ")}") unless STATES.includes?(state)
      Term.new(field, state, negated)
    end

    def empty? : Bool
      @terms.empty?
    end

    # The entries of *database* that match, ordered by path.
    def select(database : AssetDatabase) : Array(AssetDatabase::Entry)
      used = nil.as(Set(String)?)
      database.entries.select do |entry|
        @terms.all? do |term|
          matched = case term.field
                    when nil      then text?(entry, term.value)
                    when "kind"   then entry.kind == term.value
                    when "ext"    then File.extname(entry.path).lchop('.').compare(term.value.lchop('.'), case_insensitive: true).zero?
                    when "in"     then within?(entry.path, term.value)
                    when "id"     then entry.id.try(&.downcase.includes?(term.value.downcase)) || false
                    when "label"  then entry.labels.any? { |label| label.compare(term.value, case_insensitive: true).zero? }
                    when "uses"   then database.entry?(term.value).try { |other| entry.dependencies.includes?(other.guid) } || false
                    when "usedby" then database.entry?(term.value).try(&.dependencies.includes?(entry.guid)) || false
                    else
                      used ||= database.used_guids
                      state?(database, entry, term.value, used)
                    end
          matched != term.negated
        end
      end
    end

    private def text?(entry : AssetDatabase::Entry, text : String) : Bool
      needle = text.downcase
      entry.path.downcase.includes?(needle) || entry.id.try(&.downcase.includes?(needle)) || false
    end

    private def within?(path : String, folder : String) : Bool
      prefix = folder.strip('/')
      prefix.empty? || path.starts_with?("#{prefix}/")
    end

    private def state?(database : AssetDatabase, entry : AssetDatabase::Entry, state : String, used : Set(String)) : Bool
      case state
      when "used"   then used.includes?(entry.guid)
      when "named"  then !entry.id.nil?
      when "failed" then database.import_status(entry.guid).try(&.failed?) || false
      when "stale"  then database.artifact_key(entry.guid).try { |key| !database.cache.includes?(key) } || false
      else               !entry.unresolved.empty?
      end
    end
  end
end
