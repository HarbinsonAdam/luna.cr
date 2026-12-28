module Luna
  class TransactionCallbacks
    getter after_commit = [] of Proc(Nil)
    getter after_rollback = [] of Proc(Nil)
  end

  # Transaction state belongs to the current fiber. Fibers can move between
  # execution-context threads, so thread-local storage can leak a transaction
  # into unrelated work or lose it after a yield.
  class ::Fiber
    property luna_context_connection : DB::Connection?
    property luna_context_connection_name : Symbol?
    property luna_context_transaction_depth : Int32 = 0
    property luna_context_transaction_callbacks : Luna::TransactionCallbacks?
  end

  class ::Thread
    property luna_context_connection : DB::Connection?
    property luna_context_connection_name : Symbol?
    property luna_context_transaction_depth : Int32 = 0
    property luna_context_transaction_callbacks : Luna::TransactionCallbacks?
  end

  module Context
    private def self.current_context : ::Fiber | ::Thread
      {% if compare_versions(Crystal::VERSION, "1.22.0") >= 0 %}
        ::Fiber.current? || ::Thread.current
      {% else %}
        ::Fiber.current
      {% end %}
    end

    def self.with_connection(conn : DB::Connection, connection_name : Symbol? = nil, &)
      context = current_context
      prev = context.luna_context_connection
      prev_name = context.luna_context_connection_name
      context.luna_context_connection = conn
      context.luna_context_connection_name = connection_name
      begin
        yield
      ensure
        context.luna_context_connection = prev
        context.luna_context_connection_name = prev_name
      end
    end

    def self.current_connection : DB::Connection?
      current_context.luna_context_connection
    end

    def self.current_connection_name : Symbol?
      current_context.luna_context_connection_name
    end

    def self.current_transaction_callbacks : Luna::TransactionCallbacks?
      current_context.luna_context_transaction_callbacks
    end

    def self.with_transaction_callbacks(callbacks : Luna::TransactionCallbacks, &)
      context = current_context
      previous = context.luna_context_transaction_callbacks
      context.luna_context_transaction_callbacks = callbacks
      begin
        yield
      ensure
        context.luna_context_transaction_callbacks = previous
      end
    end

    def self.transaction_depth : Int32
      current_context.luna_context_transaction_depth
    end

    def self.in_transaction? : Bool
      transaction_depth > 0
    end

    def self.with_transaction(&)
      context = current_context
      context.luna_context_transaction_depth += 1
      begin
        yield
      ensure
        context.luna_context_transaction_depth -= 1
      end
    end
  end
end
