module Luna
  # Register work to run after the current transaction commits. Outside a
  # transaction the callback runs immediately.
  def self.after_commit(&callback : ->) : Nil
    if Context.in_transaction?
      callbacks = Context.current_transaction_callbacks || raise "Transaction callback context is unavailable"
      callbacks.after_commit << callback
    else
      callback.call
    end
  end

  # Register work to run after the current transaction rolls back. Outside a
  # transaction there is no rollback event, so the callback is ignored.
  def self.after_rollback(&callback : ->) : Nil
    return unless Context.in_transaction?
    callbacks = Context.current_transaction_callbacks || raise "Transaction callback context is unavailable"
    callbacks.after_rollback << callback
  end

  # Global transaction helper, similar to ActiveRecord::Base.transaction.
  # Raises rollback of current tx when Luna::Rollback is raised and swallows it.
  def self.transaction(connection_name : Symbol = :default, &)
    if Luna::Context.current_connection
      current_name = Luna::Context.current_connection_name
      unless current_name == connection_name
        raise ArgumentError.new("Cannot nest Luna transaction for connection '#{connection_name}' inside transaction for '#{current_name || "unknown"}'")
      end
      begin
        Luna::Context.with_transaction { yield }
      rescue Luna::Rollback
      end
      return
    end

    db = Setup.db_connections(connection_name)
    tx_started_at = Time.monotonic
    callbacks = TransactionCallbacks.new
    Luna::Logging.log_transaction("begin transaction")
    begin
      Luna::Context.with_transaction_callbacks(callbacks) do
        db.transaction do |tx|
          Luna::Context.with_connection(tx.connection, connection_name) do
            Luna::Context.with_transaction { yield }
          end
        end
      end
    rescue Luna::Rollback
      elapsed_ms = (Time.monotonic - tx_started_at).total_milliseconds
      Luna::Logging.log_transaction("rollback transaction", elapsed_ms)
      callbacks.after_rollback.each(&.call)
      return
    rescue ex
      callbacks.after_rollback.each(&.call)
      raise ex
    end
    elapsed_ms = (Time.monotonic - tx_started_at).total_milliseconds
    Luna::Logging.log_transaction("commit transaction", elapsed_ms)
    callbacks.after_commit.each(&.call)
  end
end
