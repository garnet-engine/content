require "json"

module Garnet::Content
  # One import setting an importer accepts, described so tools can edit it:
  # a `:boolean`, `:number`, `:integer`, `:string` or `:choice` (one of
  # *options*), with its default, an optional label and a range for numbers.
  #
  # ```
  # SettingField.new("mipmaps", :boolean, JSON::Any.new(false), label: "Mipmaps")
  # SettingField.new("filter", :choice, JSON::Any.new("linear"), options: ["nearest", "linear"])
  # ```
  struct SettingField
    KINDS = {:boolean, :number, :integer, :string, :choice}

    getter key : String, kind : Symbol, default : JSON::Any, label : String?
    getter minimum : Float64?, maximum : Float64?, options : Array(String)?

    def initialize(@key : String, @kind : Symbol, @default : JSON::Any, @label : String? = nil,
                   @minimum : Float64? = nil, @maximum : Float64? = nil, @options : Array(String)? = nil)
      raise ArgumentError.new("Unknown setting kind #{kind}") unless KINDS.includes?(kind)
      raise ArgumentError.new("Choice setting #{key} needs options") if kind == :choice && options.try(&.empty?) != false
      check(default)
    end

    # *value* when it suits this field; raises `ArgumentError` otherwise.
    def check(value : JSON::Any) : JSON::Any
      case kind
      when :boolean
        raise ArgumentError.new("Setting #{key} must be true or false") if value.as_bool?.nil?
      when :number, :integer
        check_number(value)
      when :string
        raise ArgumentError.new("Setting #{key} must be text") unless value.as_s?
      else
        text = value.as_s? || raise ArgumentError.new("Setting #{key} must be text")
        choices = options || [] of String
        raise ArgumentError.new("Setting #{key} must be one of #{choices.join(", ")}") unless choices.includes?(text)
      end
      value
    end

    # The JSON Schema of this setting's values, with its label as the title.
    def json_schema : JSON::Any
      schema = {} of String => JSON::Any
      case kind
      when :boolean then schema["type"] = JSON::Any.new("boolean")
      when :integer then schema["type"] = JSON::Any.new("integer")
      when :number  then schema["type"] = JSON::Any.new("number")
      when :string  then schema["type"] = JSON::Any.new("string")
      else               schema["enum"] = JSON::Any.new((options || [] of String).map { |option| JSON::Any.new(option) })
      end
      minimum.try { |low| schema["minimum"] = JSON::Any.new(low) }
      maximum.try { |high| schema["maximum"] = JSON::Any.new(high) }
      label.try { |text| schema["title"] = JSON::Any.new(text) }
      schema["default"] = default
      JSON::Any.new(schema)
    end

    private def check_number(value : JSON::Any) : Nil
      number = value.as_f? || value.as_i64?.try(&.to_f) || raise ArgumentError.new("Setting #{key} must be a number")
      raise ArgumentError.new("Setting #{key} must be a whole number") if kind == :integer && number != number.round
      minimum.try { |low| raise ArgumentError.new("Setting #{key} must be at least #{low}") if number < low }
      maximum.try { |high| raise ArgumentError.new("Setting #{key} must be at most #{high}") if number > high }
    end
  end

  # Turns one source file of a kind into a derived artifact for an `AssetDatabase`.
  #
  # Register one importer per kind with `AssetDatabase#register`. An importer
  # is identified by `#kind` and `#version`; bump the version whenever its
  # output changes so cached artifacts are rebuilt. Import settings come from
  # the asset's sidecar (see `AssetDatabase`), starting from `#default_settings`.
  #
  # Override hooks as needed:
  # * `#import` writes the artifact. The default copies the source bytes.
  # * `#dependencies` extracts references (asset IDs, GUIDs or paths relative
  #   to the asset) from the source.
  # * `#thumbnail` returns preview bytes for tools.
  abstract class Importer
    # Returns the asset kind this importer handles.
    abstract def kind : String

    # Returns the lowercase file extensions (including the dot) that default to this kind.
    def extensions : Array(String)
      [] of String
    end

    # Reports whether this importer claims the untracked file at *path*
    # (on disk at *absolute_path*). Defaults to matching `#extensions`
    # (supporting compound suffixes such as `.music.json` and `.sfxbank.json`).
    def claims?(path : String, absolute_path : String) : Bool
      base = File.basename(path).downcase
      extensions.any? do |ext|
        next false if ext.empty?
        normalized = ext.downcase
        base.size > normalized.size && base.ends_with?(normalized)
      end
    end

    # Returns the output version. Changing it invalidates cached artifacts.
    def version : Int32
      1
    end

    # The import settings this importer reads, for tools to edit; none by
    # default.
    def settings_fields : Array(SettingField)
      [] of SettingField
    end

    # Returns each field's default. New sidecars start empty and imports
    # fill these in (see `#complete_settings`).
    def default_settings : JSON::Any
      JSON::Any.new(settings_fields.to_h { |field| {field.key, field.default} })
    end

    # *settings* checked, keeping only what differs from the defaults: an
    # unknown key or a bad value raises `ArgumentError`, and a field set to
    # its default is dropped, so sidecars store only real choices and a new
    # importer default reaches every asset that never chose otherwise. An
    # importer without fields accepts any object. `#complete_settings`
    # fills the defaults back in for an import.
    #
    # The reserved `"platforms"` key holds per-platform overrides: an object
    # from a platform name (such as `"desktop"`, `"ios"` or `"metal"`) to a
    # partial settings object whose keys and values are checked like the
    # base settings. Overrides are kept even when they equal a default,
    # since they replace the base value on that platform.
    # `.resolve_settings` applies them.
    #
    # ```
    # importer.validate_settings(JSON.parse(%({"compression": "bc7", "mipmaps": false,
    #   "platforms": {"ios": {"compression": "astc_6x6"}}})))
    # # => {"compression": "bc7", "platforms": {"ios": {"compression": "astc_6x6"}}}
    # ```
    def validate_settings(settings : JSON::Any) : JSON::Any
      values = settings.as_h? || raise ArgumentError.new("Import settings must be a JSON object")
      fields = settings_fields
      return settings if fields.empty?
      unknown = values.keys - fields.map(&.key) - [PLATFORMS]
      raise ArgumentError.new("Unknown import setting #{unknown.first} for #{kind}") unless unknown.empty?
      defaults = default_settings
      result = {} of String => JSON::Any
      fields.each do |field|
        value = values[field.key]? || next
        field.check(value)
        result[field.key] = value unless (default = defaults[field.key]?) && Importer.same_value?(value, default)
      end
      if overrides = values[PLATFORMS]?
        checked = validate_overrides(overrides, fields)
        result[PLATFORMS] = checked unless checked.as_h.empty?
      end
      JSON::Any.new(result)
    end

    # *settings* with every field present: missing fields take their
    # defaults. The `"platforms"` overrides stay as they are; resolve them
    # first (`.resolve_settings`) for the values one build imports with.
    # Importers receive complete settings from `AssetDatabase`.
    def complete_settings(settings : JSON::Any) : JSON::Any
      values = settings.as_h? || return settings
      defaults = default_settings.as_h? || return settings
      return settings if defaults.each_key.all? { |key| values.has_key?(key) }
      JSON::Any.new(defaults.merge(values))
    end

    # The keys of *settings* (not its overrides) whose values equal their
    # field's default: what `#validate_settings` would drop.
    def default_keys(settings : JSON::Any) : Array(String)
      values = settings.as_h? || return [] of String
      defaults = default_settings
      settings_fields.compact_map do |field|
        value = values[field.key]? || next
        default = defaults[field.key]? || next
        field.key if Importer.same_value?(value, default)
      end
    end

    # Whether two setting values are equal, comparing numbers by value so
    # `1` and `1.0` match.
    def self.same_value?(a : JSON::Any, b : JSON::Any) : Bool
      if (x = a.raw).is_a?(Int64 | Float64) && (y = b.raw).is_a?(Int64 | Float64)
        x.to_f == y.to_f
      else
        a == b
      end
    end

    # The sidecar key that holds per-platform setting overrides.
    PLATFORMS = "platforms"

    # The JSON Schema of this importer's settings (see `#validate_settings`):
    # each field's schema, and per-platform overrides under `"platforms"`.
    # An importer without fields accepts any object.
    def settings_schema : JSON::Any
      fields = settings_fields
      properties = fields.to_h { |field| {field.key, field.json_schema} }
      override = JSON::Any.new({
        "type"                 => JSON::Any.new("object"),
        "properties"           => JSON::Any.new(properties.dup),
        "additionalProperties" => JSON::Any.new(false),
      })
      properties[PLATFORMS] = JSON::Any.new({
        "type"                 => JSON::Any.new("object"),
        "description"          => JSON::Any.new("Overrides per platform, such as desktop, ios or metal"),
        "additionalProperties" => override,
      })
      JSON::Any.new({
        "$schema"              => JSON::Any.new("https://json-schema.org/draft/2020-12/schema"),
        "title"                => JSON::Any.new("#{kind} import settings"),
        "type"                 => JSON::Any.new("object"),
        "properties"           => JSON::Any.new(properties),
        "additionalProperties" => JSON::Any.new(fields.empty?),
      })
    end

    # *settings* for a build targeting *platforms*: the base settings with
    # the `"platforms"` overrides of each listed platform applied in order
    # (a later platform wins), and without the `"platforms"` key itself.
    #
    # ```
    # settings = JSON.parse(%({"compression": "bc7", "platforms": {"metal": {"compression": "astc_6x6"}}}))
    # Importer.resolve_settings(settings, ["desktop", "metal"])["compression"] # => "astc_6x6"
    # Importer.resolve_settings(settings, ["desktop", "gl"])["compression"]    # => "bc7"
    # ```
    def self.resolve_settings(settings : JSON::Any, platforms : Enumerable(String)) : JSON::Any
      values = settings.as_h? || return settings
      overrides = values[PLATFORMS]?.try(&.as_h?)
      return settings unless overrides || values.has_key?(PLATFORMS)
      result = values.reject(PLATFORMS)
      platforms.each do |platform|
        overrides.try(&.[platform]?).try(&.as_h?).try { |changes| result.merge!(changes) }
      end
      JSON::Any.new(result)
    end

    # Extra text mixed into this importer's artifact cache keys for
    # *settings*; empty by default. Return something that names what the
    # output depends on beyond the source, settings and `#version`, such as
    # an external encoder's version or its absence, so artifacts made
    # without a tool are rebuilt once it is installed.
    def cache_salt(settings : JSON::Any) : String
      ""
    end

    private def validate_overrides(overrides : JSON::Any, fields : Array(SettingField)) : JSON::Any
      platforms = overrides.as_h? || raise ArgumentError.new("Setting platforms must map platform names to settings")
      JSON::Any.new(platforms.to_h do |platform, changes|
        values = changes.as_h? || raise ArgumentError.new("Platform #{platform} settings must be a JSON object")
        checked = values.to_h do |key, value|
          field = fields.find(&.key.==(key)) || raise ArgumentError.new("Unknown import setting #{key} for #{kind} on #{platform}")
          {key, field.check(value)}
        end
        {platform, JSON::Any.new(checked)}
      end)
    end

    # Writes the derived artifact for *source* to *output*.
    def import(source : Source, settings : JSON::Any, output : IO) : Nil
      source.open { |io| IO.copy(io, output) }
    end

    # Returns the references *source* depends on.
    def dependencies(source : Source, settings : JSON::Any) : Array(String)
      [] of String
    end

    # Returns thumbnail bytes for *source*, or `nil` when the kind has none.
    def thumbnail(source : Source, settings : JSON::Any) : Bytes?
      nil
    end

    # Registers *importer* as the process-wide default for its kind and returns it.
    #
    # Format shards call this when required, so an application gets an
    # importer for each format it links. Defaults are never used implicitly:
    # an `AssetDatabase` adopts them only through `AssetDatabase#register_defaults`.
    # A later registration for the same kind replaces the earlier one, which
    # lets an application override a shard's default before adopting them.
    #
    # ```
    # Garnet::Content::Importer.register(
    #   Garnet::Content::Importer.loader("svg", [".svg"], Garnet::SVG::Document))
    # ```
    def self.register(importer : Importer) : Importer
      raise ArgumentError.new("Default importers require a kind") if importer.kind.empty?
      DefaultImporters.lock.synchronize { DefaultImporters.table[importer.kind] = importer }
      importer
    end

    # Removes and returns the process-wide default for *kind*, or `nil` if there is none.
    def self.unregister(kind : String) : Importer?
      DefaultImporters.lock.synchronize { DefaultImporters.table.delete(kind) }
    end

    # Returns the process-wide default importers in registration order.
    def self.defaults : Array(Importer)
      DefaultImporters.lock.synchronize { DefaultImporters.table.values }
    end

    # Returns the process-wide default importer for *kind*, or `nil`.
    def self.default?(kind : String) : Importer?
      DefaultImporters.lock.synchronize { DefaultImporters.table[kind]? }
    end

    # Wraps a loader type with a `load(source : Content::Source)` class method.
    #
    # ```
    # textures = Garnet::Content::Importer.loader("texture", [".png"], Texture)
    # ```
    def self.loader(kind : String, extensions : Array(String), loader : L.class, *, version : Int32 = 1) forall L
      LoaderImporter(typeof(L.load(MemorySource.new(Bytes.empty)))).new(kind, extensions, version: version) do |source, _settings|
        L.load(source)
      end
    end
  end

  # Holds `Importer.defaults`. Class variables are per subclass in Crystal, so
  # the table lives outside the `Importer` hierarchy.
  private class DefaultImporters
    class_getter lock = Mutex.new
    class_getter table = {} of String => Importer
  end

  # Adapts any loader to the `Importer` interface.
  #
  # The loader validates the source during import and decodes artifacts at
  # runtime. Use the class overload for format shards that follow the
  # `X.load(source : Content::Source)` convention:
  #
  # ```
  # textures = Garnet::Content::Importer.loader("texture", [".png"], Texture)
  # database.register(textures)
  # texture = textures.load(database.import("ui/button")) # => Texture
  # ```
  #
  # Pass a block for loaders with other signatures or that consume settings.
  class LoaderImporter(T) < Importer
    getter kind : String
    getter extensions : Array(String)
    getter version : Int32
    getter settings_fields : Array(SettingField)
    @default_settings : JSON::Any?
    @load : Proc(Source, JSON::Any, T)
    @dependencies : Proc(Source, JSON::Any, Array(String))?
    @thumbnail : Proc(Source, JSON::Any, Bytes?)?

    # Wraps a block that decodes a source with its import settings.
    # *settings_fields* describe those settings; *default_settings*
    # overrides the defaults they give.
    def initialize(@kind : String, @extensions : Array(String) = [] of String, *, @version : Int32 = 1,
                   @default_settings : JSON::Any? = nil,
                   @settings_fields : Array(SettingField) = [] of SettingField,
                   @dependencies : Proc(Source, JSON::Any, Array(String))? = nil,
                   @thumbnail : Proc(Source, JSON::Any, Bytes?)? = nil,
                   &@load : Source, JSON::Any -> T)
    end

    def default_settings : JSON::Any
      @default_settings || super
    end

    # Validates *source* with the loader, then copies it as the artifact.
    def import(source : Source, settings : JSON::Any, output : IO) : Nil
      @load.call(source, settings)
      super
    end

    # Decodes an artifact (or source) with the wrapped loader. Missing
    # settings take their defaults (see `#complete_settings`).
    def load(source : Source, settings : JSON::Any = default_settings) : T
      @load.call(source, complete_settings(Importer.resolve_settings(settings, [] of String)))
    end

    def dependencies(source : Source, settings : JSON::Any) : Array(String)
      @dependencies.try(&.call(source, settings)) || [] of String
    end

    def thumbnail(source : Source, settings : JSON::Any) : Bytes?
      @thumbnail.try(&.call(source, settings))
    end
  end

  # Stores derived artifacts keyed by source revision, settings and importer version.
  #
  # Each key is the SHA-256 of the importer kind and version, the source's
  # SHA-256 revision, the canonical settings JSON and the importer's
  # `Importer#cache_salt`, when it has one. Artifacts are written
  # to a temporary file and renamed into place, so readers never observe a
  # partial artifact. A key's artifact never changes once written.
  class ArtifactCache
    # Returns the absolute cache directory.
    getter directory : String

    def initialize(directory : String)
      @directory = File.expand_path(directory)
    end

    # Returns the cache key for *revision* imported by *importer* with *settings*.
    def key(revision : String, settings : JSON::Any, importer : Importer) : String
      text = "#{importer.kind}\0#{importer.version}\0#{revision}\0#{ArtifactCache.canonical(settings)}"
      salt = importer.cache_salt(settings)
      text += "\0#{salt}" unless salt.empty?
      Content.sha256(text)
    end

    # Returns the cache-relative path of *key*.
    def relative_path(key : String) : String
      "#{key[0, 2]}/#{key}"
    end

    # Reports whether the artifact for *key* exists.
    def includes?(key : String) : Bool
      File.exists?(File.join(@directory, relative_path(key)))
    end

    # Returns the artifact for *key*, writing it with the block when absent.
    def fetch(key : String, & : IO ->) : FileSource
      path = File.join(@directory, relative_path(key))
      unless File.exists?(path)
        Dir.mkdir_p(File.dirname(path))
        temp = File.tempfile(".artifact-", dir: File.dirname(path))
        begin
          yield temp
          temp.close
          File.rename(temp.path, path)
        ensure
          temp.close unless temp.closed?
          File.delete?(temp.path)
        end
      end
      FileSource.new(path)
    end

    # Returns the absolute path the artifact for *key* has (or would have).
    def path(key : String) : String
      File.join(@directory, relative_path(key))
    end

    # Writes the artifact for *key* with the block even when one exists,
    # replacing it in one rename once the block returns. If the block
    # raises, the existing artifact stays.
    def replace(key : String, & : IO ->) : FileSource
      target = path(key)
      Dir.mkdir_p(File.dirname(target))
      temp = File.tempfile(".artifact-", dir: File.dirname(target))
      begin
        yield temp
        temp.close
        File.rename(temp.path, target)
      ensure
        temp.close unless temp.closed?
        File.delete?(temp.path)
      end
      FileSource.new(target)
    end

    # Deletes the artifact for *key*, if any.
    def delete(key : String) : Nil
      File.delete?(File.join(@directory, relative_path(key)))
    end

    # Deletes artifacts whose keys are not in *keep*.
    def prune(keep : Enumerable(String)) : Nil
      wanted = keep.to_set
      return unless Dir.exists?(@directory)
      # Lists the two levels rather than globbing them: `Dir.glob` reads `\`
      # in Windows paths as an escape and would match nothing.
      Dir.each_child(@directory) do |bucket|
        bucket_dir = File.join(@directory, bucket)
        next unless File.directory?(bucket_dir)
        Dir.each_child(bucket_dir) do |name|
          File.delete?(File.join(bucket_dir, name)) unless wanted.includes?(name)
        end
      end
    end

    # Serializes *value* with object keys sorted, for stable hashing.
    def self.canonical(value : JSON::Any) : String
      JSON.build { |json| canonical(value, json) }
    end

    private def self.canonical(value : JSON::Any, json : JSON::Builder) : Nil
      if hash = value.as_h?
        json.object do
          hash.keys.sort!.each { |key| json.field(key) { canonical(hash[key], json) } }
        end
      elsif array = value.as_a?
        json.array { array.each { |item| canonical(item, json) } }
      else
        value.to_json(json)
      end
    end
  end
end
