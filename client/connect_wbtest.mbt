///|
fn connect_backend_packet(
  tag : Byte,
  payload : @buffer.Buffer,
) -> Bytes raise @proto.ProtocolError {
  let packet = Buffer()
  packet.write_byte(tag)
  packet.write_int_be(@proto.i32_from_usize(payload.length() + 4))
  packet.write_bytesview(payload.to_bytes())
  packet.to_bytes()
}

///|
fn auth_ok_packet() -> Bytes raise @proto.ProtocolError {
  let payload = Buffer()
  payload.write_int_be(0)
  connect_backend_packet(@backend.AUTHENTICATION_TAG, payload)
}

///|
fn parameter_status_packet(
  name : String,
  value : String,
) -> Bytes raise @proto.ProtocolError {
  let payload = Buffer()
  payload.write_bytesview(@proto.utf8_encode(name))
  payload.write_byte(0)
  payload.write_bytesview(@proto.utf8_encode(value))
  payload.write_byte(0)
  connect_backend_packet(@backend.PARAMETER_STATUS_TAG, payload)
}

///|
fn backend_key_data_packet(
  process_id : Int32,
  secret_key : Int32,
) -> Bytes raise @proto.ProtocolError {
  let payload = Buffer()
  payload.write_int_be(process_id)
  payload.write_int_be(secret_key)
  connect_backend_packet(@backend.BACKEND_KEY_DATA_TAG, payload)
}

///|
fn ready_for_query_packet(status : Byte) -> Bytes raise @proto.ProtocolError {
  let payload = Buffer()
  payload.write_byte(status)
  connect_backend_packet(@backend.READY_FOR_QUERY_TAG, payload)
}

///|
fn make_shared(
  group? : @async.TaskGroup[Unit],
  parameters~ : Map[String, String] = {},
  closed~ : Bool = false,
  closing~ : Bool = false,
) -> Shared {
  let types : Map[@proto.Oid, Type] = Map([])
  seed_builtin_types(types)
  let ready = Completion::new()
  ready.complete(None)
  let control = test_control(group)
  {
    config: Config(
      "127.0.0.1",
      user="moon",
      database="moondb",
      password="moonpass",
      port=55432,
      ssl_mode=Disable,
      application_name="moonbit-postgres-connect-wbtest",
    ),
    driver_request: Ref(None),
    request_control: Ref(None),
    next_request_id: Ref(0L),
    requests: Queue(kind=Unbounded),
    async_messages: Queue(kind=Unbounded),
    dropped_async_messages: Ref(0L),
    async_message_handler: Ref(None),
    connection_id: connection_ids.allocate(),
    root_transaction_occupancy: Ref(0),
    control,
    ready,
    done: Completion::new(),
    started: Ref(true),
    runtime_error: Ref(None),
    parameters,
    types,
    process_id: Ref(321),
    secret_key: Ref(654),
    transaction_status: Ref(b'I'),
    closed: Ref(closed),
    closing: Ref(closing),
    shutdown_requested: Ref(false),
    aborted: Ref(false),
    operation_gate: OperationGate::new(),
    driver_task: Ref(None),
    next_id: Ref(0),
  }
}

///|
test "client transaction idle requires successful readiness and an open idle status" {
  let shared = make_shared()
  let client : Client = { shared, }

  assert_true(client.is_transaction_idle())
  shared.transaction_status.val = b'T'
  assert_false(client.is_transaction_idle())
  shared.transaction_status.val = b'E'
  assert_false(client.is_transaction_idle())
  shared.transaction_status.val = b'I'

  shared.ready.done.val = false
  assert_false(client.is_transaction_idle())
  shared.ready.done.val = true
  shared.ready.error.val = Some(ClientError::NotReady)
  assert_false(client.is_transaction_idle())
  shared.ready.error.val = None

  shared.closed.val = true
  assert_false(client.is_transaction_idle())
}

///|
async fn start_test_client(
  config : Config,
  group : @async.TaskGroup[Unit],
) -> Client {
  let (client, executor) = Client::create(config)
  group.spawn_bg(allow_failure=true, () => executor.run())
  client.ready()
  client
}

///|
async test "connect captures startup state and shutdown waits for the driver" {
  @async.with_task_group(group => {
    let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
    defer server.close()

    group.spawn_bg(() => {
      let (conn, _) = server.accept()
      defer conn.close()
      read_startup_packet(conn)
      conn.write(auth_ok_packet())
      conn.write(parameter_status_packet("client_encoding", "UTF8"))
      conn.write(
        parameter_status_packet(
          "application_name", "moonbit-postgres-connect-wbtest",
        ),
      )
      conn.write(backend_key_data_packet(321, 654))
      conn.write(ready_for_query_packet(b'I'))
      // The executor-owned driver sends a five-byte Terminate frame on shutdown.
      ignore(conn.read_exactly(5))
    })

    let client = start_test_client(
      Config(
        "127.0.0.1",
        user="moon",
        database="moondb",
        password="moonpass",
        port=server.addr.port(),
        ssl_mode=Disable,
        application_name="moonbit-postgres-connect-wbtest",
        connect_timeout_ms=200,
      ),
      group,
    )

    @debug.assert_eq(client.is_closed(), false)
    @debug.assert_eq(client.parameter("client_encoding"), Some("UTF8"))
    @debug.assert_eq(client.parameter("missing"), None)
    @debug.assert_eq(
      client.parameter("application_name"),
      Some("moonbit-postgres-connect-wbtest"),
    )

    let token = client.cancel_token()
    @debug.assert_eq(token.process_id(), 321)
    @debug.assert_eq(token.secret_key.val, 654)

    client.shared.types[99999U] = Type::unknown(99999U, name="tmp")
    client.clear_type_cache()
    assert_true(client.shared.types.get(Type::bool().oid) == Some(Type::bool()))
    assert_true(client.shared.types.get(99999U) is None)

    client.shutdown()
    assert_true(client.is_closed())
    client.shutdown()
  })
}

///|
async test "close discards plaintext transport without terminate" {
  @async.with_task_group(group => {
    let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
    defer server.close()

    let server_task = group.spawn(() => {
      let (conn, _) = server.accept()
      defer conn.close()
      read_startup_packet(conn)
      conn.write(auth_ok_packet())
      conn.write(backend_key_data_packet(321, 654))
      conn.write(ready_for_query_packet(b'I'))
      // Close must discard TCP without writing PostgreSQL's Terminate frame.
      conn.read_some(max_len=5)
    })

    let client = start_test_client(
      Config(
        "127.0.0.1",
        user="moon",
        database="moondb",
        password="moonpass",
        port=server.addr.port(),
        ssl_mode=Disable,
        application_name="moonbit-postgres-abort-wbtest",
        connect_timeout_ms=200,
      ),
      group,
    )

    assert_true(!client.is_closed())
    client.close()
    assert_true(client.is_closed())
    client.close()
    assert_true(client.is_closed())
    let trailing = @async.with_timeout(1000, () => server_task.wait())
    assert_true(trailing is None)
  })
}

///|
async test "connect timeout surfaces protocol timeout" {
  @async.with_task_group(group => {
    let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
    defer server.close()

    let server_task = group.spawn(() => {
      let (conn, _) = server.accept()
      defer conn.close()
      read_startup_packet(conn)
      conn.read_some(max_len=5)
    })

    let result = expect_error_async(() => {
      start_test_client(
        Config(
          "127.0.0.1",
          user="moon",
          database="moondb",
          password="moonpass",
          port=server.addr.port(),
          ssl_mode=Disable,
          application_name="moonbit-postgres-connect-timeout",
          connect_timeout_ms=10,
        ),
        group,
      )
    })
    guard result is ClientError::Protocol(message) else {
      fail("expected timeout error")
    }
    @debug.assert_eq(message, "connection timed out")
    let trailing = @async.with_timeout(1000, () => server_task.wait())
    assert_true(trailing is None)
  })
}

///|
async test "client shutdown handles closed request queue and check_connection rejects closed runtime" {
  let shared = make_shared()
  let client : Client = { shared, }

  shared.requests.close()
  client.shutdown()
  @debug.assert_eq(shared.closed.val, true)
  @debug.assert_eq(shared.closing.val, true)

  let closed_shared = make_shared(closed=true)
  let closed_client : Client = { shared: closed_shared, }
  let result = expect_error_async(() => closed_client.check_connection())
  guard result is ClientError::Closed(message) else {
    fail("expected closed connection error")
  }
  @debug.assert_eq(message, "connection is closed")
}

///|
async test "cancel token returns early when connection is already closed" {
  let shared = make_shared(closed=true)
  let client : Client = { shared, }
  let token = client.cancel_token()
  token.cancel()
  @debug.assert_eq(token.process_id(), 321)
  @debug.assert_eq(token.secret_key.val, 654)
}

///|
async test "a cancelled shutdown can be resumed without queuing another terminate" {
  @async.with_task_group(group => {
    let shared = make_shared()
    let client : Client = { shared, }
    let first_shutdown = group.spawn(allow_failure=true, () => client.shutdown())
    let request = shared.requests.get()
    assert_true(request.kind is Terminate)

    first_shutdown.cancel()
    let _ = first_shutdown.wait() catch { _ => () }

    let resumed_started : @async.Queue[Unit] = Queue(kind=Unbounded)
    let resumed_shutdown = group.spawn(() => {
      resumed_started.put(())
      client.shutdown()
    })
    resumed_started.get()
    @async.sleep(1)
    let extra = shared.requests.try_get() catch { _ => None }
    assert_true(extra is None)

    close_runtime(shared)
    shared.done.complete(None)
    ignore(resumed_shutdown.wait())
    assert_true(client.is_closed())
  })
}
