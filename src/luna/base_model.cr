abstract class Luna::BaseModel < ActiveModel::Model
  include ActiveModel::Callbacks
  include ActiveModel::Validation
  include Luna::Sti
  include Luna::StateMachine
  include Luna::Associations

  # inside Luna::BaseModel

  @[JSON::Field(ignore: true)]
  @__preloaded_one : Hash(Symbol, Luna::BaseModel?) = Hash(Symbol, Luna::BaseModel?).new

  @[JSON::Field(ignore: true)]
  @__preloaded_many : Hash(Symbol, Array(Luna::BaseModel)) = Hash(Symbol, Array(Luna::BaseModel)).new

  @@connection_name : Symbol = :default
  @@primary_key_field : String = "id"
  @@id_caches : Hash(String, Hash(Int64, NamedTuple(snapshot: String, expires_at: Time))) = Hash(String, Hash(Int64, NamedTuple(snapshot: String, expires_at: Time))).new

  setter fetched : Bool = false

  @[JSON::Field(ignore: true)]
  @destroyed = false

  def destroyed? : Bool
    @destroyed
  end

  private def ensure_not_destroyed! : Nil
    raise RecordDestroyedError.new(self.class.name) if @destroyed
  end

  private def valid_for_create? : Bool
    return true if valid?
    return false unless read_attribute?(self.class.primary_key_field).nil?
    return false if errors.empty?

    errors.all? { |error| error.field.to_s == self.class.primary_key_field }
  end

  # --- Macros ---
  macro connection(name)
    @@connection_name = {{name}}
  end

  macro primary_key(field)
    attribute {{field.id}} : Int64
    @@primary_key_field = {{field.id.stringify}}

    def primary_key
      {{field.id}}
    end
  end

  macro cache_by_id(ttl_seconds = 60, limit = 1000)
    def self.cache_by_id_enabled? : Bool
      true
    end

    def self.cache_by_id_ttl_seconds : Int32
      {{ttl_seconds}}
    end

    def self.cache_by_id_limit : Int32
      {{limit}}
    end
  end

  # --- Class helpers ---
  def self.db_connection
    Luna::Setup.db_connections(@@connection_name)
  end

  def self.primary_key_field
    @@primary_key_field
  end

  def self.all : Relation(self)
    rel
  end

  def self.cache_by_id_enabled? : Bool
    false
  end

  def self.cache_by_id_ttl_seconds : Int32
    0
  end

  def self.cache_by_id_limit : Int32
    0
  end

  private def self.id_cache_store
    @@id_caches[self.name] ||= Hash(Int64, NamedTuple(snapshot: String, expires_at: Time)).new
  end

  private def self.cache_usable? : Bool
    cache_by_id_enabled? && cache_by_id_ttl_seconds > 0 && cache_by_id_limit > 0
  end

  private def self.read_cached_by_id(id : Int64) : self?
    return nil unless cache_usable?
    return nil if Luna::Context.in_transaction?
    cache = id_cache_store
    if entry = cache[id]?
      now = Time.utc
      if entry[:expires_at] > now
        # Touch entry to keep a simple LRU ordering in insertion-ordered Hash.
        cache.delete(id)
        cache[id] = entry

        record = self.from_json(entry[:snapshot])
        record.fetched = true
        record.clear_changes_information
        return record
      end
      cache.delete(id)
    end
    nil
  end

  def self.__write_cached_record(record : self) : Nil
    return unless cache_usable?
    if Luna::Context.in_transaction?
      __evict_cached_record(record)
      return
    end
    key = cache_key_from_record(record)
    return if key.nil?

    cache = id_cache_store
    cache.delete(key)
    cache[key] = {
      snapshot:   record.to_json,
      expires_at: Time.utc + cache_by_id_ttl_seconds.seconds,
    }
    prune_cache_limit(cache)
  end

  private def self.prune_cache_limit(cache : Hash(Int64, NamedTuple(snapshot: String, expires_at: Time))) : Nil
    while cache.size > cache_by_id_limit
      oldest_key = cache.keys.first?
      break if oldest_key.nil?
      cache.delete(oldest_key)
    end
  end

  private def self.cache_key_from_record(record : self) : Int64?
    case raw = record.read_attribute?(primary_key_field)
    when Int64
      raw
    when Int32, Int16, Int8
      raw.to_i64
    else
      nil
    end
  end

  def self.__evict_cached_record(record : self) : Nil
    return unless cache_usable?
    key = cache_key_from_record(record)
    return if key.nil?
    id_cache_store.delete(key)
  end

  def self.find(id : Int64) : self?
    if record = read_cached_by_id(id)
      return record
    end

    record = Relation(self).new.where("#{primary_key_field} = $1", id).first
    __write_cached_record(record) if record
    record
  end

  def self.find!(id : Int64) : self
    find(id) || raise(RecordNotFound.new("#{self.name} with #{primary_key_field}=#{id} not found"))
  end

  def self.find_by(filters : Hash(Symbol, DB::Any) | NamedTuple) : self?
    Relation(self).new.where(filters).first
  end

  def self.find_by!(filters : Hash(Symbol, DB::Any) | NamedTuple) : self
    find_by(filters) || raise(RecordNotFound.new("#{self.name} not found for #{filters}"))
  end

  def self.where(cond : String, *params : DB::Any) : Relation(self)
    Relation(self).new.where(cond, *params)
  end

  def self.where(filters : Hash(Symbol, DB::Any) | NamedTuple) : Relation(self)
    Relation(self).new.where(filters)
  end

  def self.__eager_load_paths(records : Array(self), paths : Array(Array(Symbol)))
    # overwritten by Associations.inherited macro
  end

  def self.from_db_row(rs : DB::ResultSet) : self
    from_db_rs(rs)
  end

  # --- Instance persistence ---
  def self.connection_name : Symbol
    @@connection_name
  end

  def self.db_dialect : Luna::SQL::Dialect
    Luna::Setup.dialect(@@connection_name)
  end

  private def dialect_supports_returning? : Bool
    case self.class.db_dialect
    when Luna::SQL::Dialect::Pg     then true
    when Luna::SQL::Dialect::Sqlite then Luna::SQL.sqlite_supports_returning?(self.class.db_connection)
    else false
    end
  end

  private def strip_returning(sql : String) : String
    # naive but effective: remove trailing " RETURNING ..."
    sql.sub(/\s+RETURNING\s+.+\z/, "")
  end

  private def assign_primary_key_from_insert(result : DB::ExecResult) : Nil
    return if dialect_supports_returning?

    primary_key_value = result.last_insert_id
    return if primary_key_value <= 0

    db_value = primary_key_value.as(DB::Any)
    __assign_field_from_db_any(self.class.primary_key_field, db_value)
  end

  def save
    ensure_not_destroyed!
    run_save_callbacks do
      if @fetched
        run_update_callbacks do
          apply_sti_discriminator!
          raise RecordNotValidError.new(errors) unless valid?

          db_data = to_db_hash(changed_attributes.compact!)
          unless db_data.empty?
            upd     = QueryBuilder.update(table_name, db_data, primary_key)
            sql     = upd.to_sql
            params  = upd.bound_params

            if dialect_supports_returning?
              Luna::Exec.query_all(self.class.db_connection, sql, params, self.class.db_dialect, self.class.name, "Update") do |rs|
                if rs.move_next
                  assign_attributes_from_json(self.class.from_db_rs(rs).to_json)
                end
              end
            else
              Luna::Exec.exec(self.class.db_connection, strip_returning(sql), params, self.class.db_dialect, self.class.name, "Update")
            end
            self.class.__write_cached_record(self)
          end
        end
      else
        run_create_callbacks do
          apply_sti_discriminator!
          raise RecordNotValidError.new(errors) unless valid_for_create?

          db_data = to_db_hash(attributes.compact!)
          ins     = QueryBuilder.insert_into(table_name, db_data)
          sql     = ins.to_sql
          params  = ins.bound_params

          if dialect_supports_returning?
            Luna::Exec.query_all(self.class.db_connection, sql, params, self.class.db_dialect, self.class.name, "Create") do |rs|
              if rs.move_next
                assign_attributes_from_json(self.class.from_db_rs(rs).to_json)
              end
            end
          else
            result = Luna::Exec.exec(self.class.db_connection, strip_returning(sql), params, self.class.db_dialect, self.class.name, "Create")
            assign_primary_key_from_insert(result)
          end

          @fetched = true
          self.class.__write_cached_record(self)
        end
      end
    end
  end

  def update
    ensure_not_destroyed!
    return unless @fetched
    run_save_callbacks do
      run_update_callbacks do
        apply_sti_discriminator!
        raise RecordNotValidError.new(errors) unless valid?

        db_data = to_db_hash(changed_attributes.compact!)
        unless db_data.empty?
          upd     = QueryBuilder.update(table_name, db_data, primary_key)
          sql     = upd.to_sql
          params  = upd.bound_params

          if dialect_supports_returning?
            Luna::Exec.query_all(self.class.db_connection, sql, params, self.class.db_dialect, self.class.name, "Update") do |rs|
              if rs.move_next
                assign_attributes_from_json(self.class.from_db_rs(rs).to_json)
              end
            end
          else
            Luna::Exec.exec(self.class.db_connection, strip_returning(sql), params, self.class.db_dialect, self.class.name, "Update")
          end
          self.class.__write_cached_record(self)
        end
      end
    end
  end

  def destroy
    ensure_not_destroyed!
    return unless @fetched
    run_destroy_callbacks do
      del = QueryBuilder.delete_from(table_name, primary_key)
      sql = del.to_sql
      params = del.bound_params

      if dialect_supports_returning?
        Luna::Exec.query_all(self.class.db_connection, sql, params, self.class.db_dialect, self.class.name, "Destroy") do |rs|
          if rs.move_next
            assign_attributes_from_json(self.class.from_db_rs(rs).to_json)
          end
        end
      else
        Luna::Exec.exec(self.class.db_connection, strip_returning(sql), params, self.class.db_dialect, self.class.name, "Destroy")
      end
      self.class.__evict_cached_record(self)
      @destroyed = true
      @fetched = false
    end
  end

  # --- Row mapping macro hook ---
  macro __customize_orm__
    def __assign_field_from_db_any(column_name : String, value : DB::Any)
      case column_name
      {% for key, opts in FIELDS %}
        when {{key.stringify}}
          {% klass = opts[:klass].resolve %}
          {% if klass.nilable? %}
            {% non_nil_klass = klass.union_types.reject(&.nilable?).first %}
            if value.nil?
              self.{{key}} = nil
            else
              {% if non_nil_klass < Enum %}
              self.{{key}} = self.class.enum_from_db(value, {{non_nil_klass}})
              {% else %}
              self.{{key}} = value.as({{opts[:klass]}})
              {% end %}
            end
          {% else %}
            {% if klass < Enum %}
            self.{{key}} = self.class.enum_from_db(value, {{klass}})
            {% else %}
            self.{{key}} = value.as({{opts[:klass]}})
            {% end %}
          {% end %}
      {% end %}
      else
        # ignore unknown columns
      end
    end

    def self.from_db_rs(rs : DB::ResultSet) : self
      stuff = new
      rs.each_column do |column_name|
        {% for key, opts in FIELDS %}
          if {{key.stringify}} == column_name
            {% klass = opts[:klass].resolve %}
            {% if klass.nilable? %}
              {% non_nil_klass = klass.union_types.reject(&.nilable?).first %}
              {% if non_nil_klass < Enum %}
                # DB::ResultSet cannot read nilable enums directly. Route
                # only this case through DB::Any; native scalar reads retain
                # each adapter's normal coercion (notably SQLite booleans).
                stuff.__assign_field_from_db_any(column_name, rs.read(DB::Any))
              {% else %}
                stuff.{{key}} = rs.read({{opts[:klass]}})
              {% end %}
            {% elsif klass < Enum %}
              stuff.__assign_field_from_db_any(column_name, rs.read(DB::Any))
            {% else %}
              stuff.{{key}} = rs.read({{opts[:klass]}})
            {% end %}
          end
        {% end %}
      end
      stuff.fetched = true
      stuff.clear_changes_information # Ensure original data is not overwritten on update
      stuff
    end
  end

  def self.rel
    Relation(self).new
  end

  def self.order(*cols : String) : Relation(self)
    rel.order(*cols)
  end

  def self.limit(n : Int32) : Relation(self)
    rel.limit(n)
  end

  def self.offset(n : Int32) : Relation(self)
    rel.offset(n)
  end

  def self.select(*cols : String) : Relation(self)
    rel.select(*cols)
  end

  def self.includes(*incs : Symbol, **nested) : Relation(self)
    rel.includes(*incs, **nested)
  end

  # Aggregates & helpers (class level)
  def self.count(column : String = "*", distinct : Bool = false) : Int64
    rel.count(column, distinct)
  end

  def self.exists?(filters : Hash(Symbol, DB::Any) | NamedTuple | Nil = nil) : Bool
    r = filters ? rel.where(filters) : rel
    r.exists?
  end

  def self.pluck(column : String, as : T.class) : Array(T) forall T
    rel.pluck(column, as: T)
  end

  def self.sum(column : String, as : T.class) : T? forall T
    rel.sum(column, as: T)
  end

  def self.avg(column : String, as : T.class) : T? forall T
    rel.avg(column, as: T)
  end

  def self.min(column : String, as : T.class) : T? forall T
    rel.min(column, as: T)
  end

  def self.max(column : String, as : T.class) : T? forall T
    rel.max(column, as: T)
  end

  # Transactions
  def self.transaction(&)
    Luna.transaction(connection_name) { yield }
  end

  # --- Table name helpers ---
  def self.table_name
    table_name_for_class(self)
  end

  def table_name
    table_name_for_class(self.class)
  end

  private def table_name_for_class(klass)
    name_parts = klass.name.split("::")
    table_name = name_parts.size == 3 ? name_parts[1].underscore : name_parts.last.underscore
    "#{table_name}s"
  end

  private def self.table_name_for_class(klass)
    name_parts = klass.name.split("::")
    table_name = name_parts.size == 3 ? name_parts[1].underscore : name_parts.last.underscore
    "#{table_name}s"
  end

  private def to_db_hash(attrs : Hash(Symbol, _)) : Hash(Symbol, DB::Any)
    out = Hash(Symbol, DB::Any).new
    attrs.each do |key, value|
      out[key] = to_db_value(value)
    end
    out
  end

  private def to_db_value(value) : DB::Any
    Luna::QueryBuilder.to_db_any(value)
  end

  def self.enum_from_db(raw : DB::Any, enum_klass : T.class) : T forall T
    case raw
    when T
      raw
    when String
      T.parse?(raw) || T.parse?(raw.upcase) ||
        raise(ArgumentError.new("Invalid #{enum_klass} value from DB: #{raw}"))
    when Int8, Int16, Int32, Int64
      T.from_value?(raw.to_i) ||
        raise(ArgumentError.new("Invalid #{enum_klass} numeric value from DB: #{raw}"))
    else
      raise ArgumentError.new("Unsupported #{enum_klass} source value from DB: #{raw.class}")
    end
  end

  def __assign_field_from_db_any(column_name : String, value : DB::Any)
    # overridden by __customize_orm__
  end

  def read_attribute(key : String) : DB::Any
    attributes.each do |k, v|
      return v.as(DB::Any) if k.to_s == key
    end
    raise KeyError.new("Unknown attribute #{key}")
  end

  def read_attribute?(key : String) : DB::Any?
    attributes.each do |k, v|
      return v.as(DB::Any) if k.to_s == key
    end
    nil
  end

  # Default preload hooks. Association macros override these and chain with previous_def.
  def set_preloaded(name : Symbol, value : Luna::BaseModel?)
    # ignore unknown associations
  end

  def set_preloaded_many(name : Symbol, value : Array(Luna::BaseModel))
    # ignore unknown associations
  end

  def get_preloaded(name : Symbol) : Luna::BaseModel?
    nil
  end

  def get_preloaded_many(name : Symbol) : Array(Luna::BaseModel)?
    nil
  end
end
