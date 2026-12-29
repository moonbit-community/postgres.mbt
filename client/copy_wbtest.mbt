///|
fn copy_test_backend_packet(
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
fn copy_test_parse_backend_message(packet : Bytes) -> @backend.Message raise {
  match @backend.Message::parse(packet[:]) {
    Some({ message, .. }) => message
    None => fail("expected complete backend message")
  }
}

///|
fn copy_test_ready_for_query_message(
  status~ : Byte = b'I',
) -> @backend.Message raise {
  let payload = Buffer()
  payload.write_byte(status)
  copy_test_parse_backend_message(
    copy_test_backend_packet(@backend.READY_FOR_QUERY_TAG, payload),
  )
}

///|
fn copy_test_copy_response_message(
  tag : Byte,
  formats : Array[Int32],
) -> @backend.Message raise {
  let payload = Buffer()
  payload.write_byte(0)
  payload.write_int16_be(@proto.checked_i16(formats.length()))
  for format in formats {
    payload.write_int16_be(@proto.checked_i16(format))
  }
  copy_test_parse_backend_message(copy_test_backend_packet(tag, payload))
}

///|
fn copy_test_copy_in_response_message(
  formats : Array[Int32],
) -> @backend.Message raise {
  copy_test_copy_response_message(@backend.COPY_IN_RESPONSE_TAG, formats)
}

///|
fn copy_test_copy_out_response_message(
  formats : Array[Int32],
) -> @backend.Message raise {
  copy_test_copy_response_message(@backend.COPY_OUT_RESPONSE_TAG, formats)
}

///|
fn copy_test_copy_data_message(data : Bytes) -> @backend.Message raise {
  let payload = Buffer()
  payload.write_bytesview(data)
  copy_test_parse_backend_message(
    copy_test_backend_packet(@backend.COPY_DATA_TAG, payload),
  )
}

///|
fn copy_test_copy_done_message() -> @backend.Message raise {
  copy_test_parse_backend_message(
    copy_test_backend_packet(@backend.COPY_DONE_TAG, Buffer()),
  )
}

///|
fn copy_test_command_complete_message(tag : String) -> @backend.Message raise {
  let payload = Buffer()
  payload.write_bytesview(@proto.utf8_encode(tag))
  payload.write_byte(0)
  copy_test_parse_backend_message(
    copy_test_backend_packet(@backend.COMMAND_COMPLETE_TAG, payload),
  )
}

///|
fn copy_test_close_complete_message() -> @backend.Message raise {
  copy_test_parse_backend_message(
    copy_test_backend_packet(@backend.CLOSE_COMPLETE_TAG, Buffer()),
  )
}

///|
fn copy_test_error_response_message(message : String) -> @backend.Message raise {
  let payload = Buffer()
  payload.write_byte(b'M')
  payload.write_bytesview(@proto.utf8_encode(message))
  payload.write_byte(0)
  payload.write_byte(0)
  copy_test_parse_backend_message(
    copy_test_backend_packet(@backend.ERROR_RESPONSE_TAG, payload),
  )
}

///|
fn copy_test_database_error(message : String) -> DatabaseError raise {
  guard copy_test_error_response_message(message) is ErrorResponse(body) else {
    fail("expected backend error response")
  }
  parse_database_error(body.fields())
}

///|
fn copy_test_row_description_message() -> @backend.Message raise {
  let payload = Buffer()
  payload.write_int16_be(1)
  payload.write_bytesview(b"value")
  payload.write_byte(0)
  payload.write_uint_be(Type::text().oid)
  payload.write_int16_be(0)
  payload.write_uint_be(Type::text().oid)
  payload.write_int16_be(-1)
  payload.write_int_be(-1)
  payload.write_int16_be(0)
  copy_test_parse_backend_message(
    copy_test_backend_packet(@backend.ROW_DESCRIPTION_TAG, payload),
  )
}

///|
fn copy_test_data_row_message(value : Bytes?) -> @backend.Message raise {
  let payload = Buffer()
  payload.write_int16_be(1)
  if value is Some(value) {
    payload.write_int_be(@proto.i32_from_usize(value.length()))
    payload.write_bytesview(value)
  } else {
    payload.write_int_be(-1)
  }
  copy_test_parse_backend_message(
    copy_test_backend_packet(@backend.DATA_ROW_TAG, payload),
  )
}

///|
fn copy_test_shared(
  background_group : @ref.Ref[@async.TaskGroup[Unit]?],
) -> Shared {
  let types : Map[@proto.Oid, Type] = Map([])
  seed_builtin_types(types)
  let ready = Completion::new()
  ready.complete(None)
  let control = DrainControl::new()
  if background_group.val is Some(group) {
    group.spawn_bg(no_wait=true, () => run_control_queue(control, group))
  } else {
    control.close()
  }
  {
    config: Config(
      "127.0.0.1",
      user="moon",
      database="moondb",
      password="moonpass",
      port=55432,
      ssl_mode=Disable,
      application_name="moonbit-postgres-copy-wbtest",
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
    parameters: {},
    types,
    process_id: Ref(11),
    secret_key: Ref(22),
    transaction_status: Ref(b'I'),
    closed: Ref(false),
    closing: Ref(false),
    shutdown_requested: Ref(false),
    aborted: Ref(false),
    operation_gate: OperationGate::new(),
    driver_task: Ref(None),
    next_id: Ref(0),
  }
}

///|
async test "client copy in streams input and returns affected rows" {
  @async.with_task_group(group => {
    let shared = copy_test_shared(Ref(None))
    let client : Client = { shared, }

    group.spawn_bg(() => {
      let request = shared.requests.get()
      guard request.kind is CopyIn else { fail("expected COPY IN request") }
      guard request.copy_input is Some(input) else {
        fail("expected copy input queue")
      }
      request.responses.put(copy_test_copy_in_response_message([0, 1]))

      match input.get() {
        Data(data) => assert_eq(data, b"alpha")
        _ => fail("expected copy data")
      }
      match input.get() {
        Finish => ()
        _ => fail("expected copy finish")
      }

      request.responses.put(copy_test_copy_done_message())
      request.responses.put(copy_test_command_complete_message("COPY 1"))
      request.responses.put(copy_test_ready_for_query_message())
    })

    let sink = client.copy_in("COPY test FROM STDIN")
    sink.send(b"alpha"[:])
    assert_eq(sink.finish(), 1)

    let send_after_finish = expect_error_async(() => sink.send(b"beta"[:]))
    guard send_after_finish is ClientError::Closed(message) else {
      fail("expected closed sink error")
    }
    assert_eq(message, "copy sink already finished")
  })
}

///|
async test "copy in input is bounded and abandoned COPY eventually queues Fail" {
  @async.with_task_group(group => {
    let input : @async.Queue[CopyInAction] = Queue(kind=Blocking(8))
    let responses : @async.Queue[@backend.Message] = Queue(kind=Unbounded)
    let gate = OperationGate::new()
    let permit = gate.acquire()
    for i in 0..<8 {
      assert_true(input.try_put(Data(Bytes::make(1, i.to_byte()))))
    }
    assert_false(input.try_put(Data(b"overflow")))

    start_abandoned_copy_in(test_control(Some(group)), input, responses, permit)
    @async.pause()
    for i in 0..<8 {
      guard input.get() is Data(data) else { fail("expected buffered data") }
      assert_eq(data, Bytes::make(1, i.to_byte()))
    }
    guard input.get() is Fail(message) else {
      fail("expected abandoned COPY failure")
    }
    assert_eq(message, copy_fail_bytes("COPY abandoned"))
    responses.put(copy_test_ready_for_query_message())

    let next = gate.acquire()
    next.release()
  })
}

///|
async test "copy in send drains an early database error before releasing permit" {
  @async.with_task_group(group => {
    let shared = copy_test_shared(Ref(Some(group)))
    let client : Client = { shared, }

    group.spawn_bg(() => {
      let request = shared.requests.get()
      guard request.copy_input is Some(input) else {
        fail("expected copy input queue")
      }
      request.responses.put(copy_test_copy_in_response_message([]))
      guard input.get() is Data(_) else { fail("expected copy data") }
      let database_error = copy_test_database_error("invalid copy row")
      request.responses.put(
        copy_test_error_response_message("invalid copy row"),
      )
      input.close(error=ClientError::Database(database_error), clear=true)
      request.responses.put(copy_test_ready_for_query_message())
    })

    let sink = client.copy_in("COPY early_error FROM STDIN")
    sink.send(b"invalid\n")
    @async.pause()
    let result = expect_error_async(() => sink.send(b"later\n"))
    guard result is ClientError::Database(database_error) else {
      fail("expected early COPY database error")
    }
    assert_eq(database_error.message, "invalid copy row")

    let next = shared.operation_gate.acquire()
    next.release()
  })
}

///|
async test "client copy in surfaces startup errors and missing startup response" {
  @async.with_task_group(group => {
    let error_shared = copy_test_shared(Ref(None))
    let error_client : Client = { shared: error_shared, }

    group.spawn_bg(() => {
      let request = error_shared.requests.get()
      request.responses.put(copy_test_error_response_message("copy denied"))
      request.responses.put(copy_test_ready_for_query_message())
    })

    let startup_error = expect_error_async(() => {
      error_client.copy_in("COPY denied FROM STDIN")
    })
    guard startup_error is ClientError::Database(err) else {
      fail("expected startup database error")
    }
    assert_eq(err.message, "copy denied")
  })

  @async.with_task_group(group => {
    let missing_shared = copy_test_shared(Ref(None))
    let missing_client : Client = { shared: missing_shared, }

    group.spawn_bg(() => {
      let request = missing_shared.requests.get()
      request.responses.put(copy_test_ready_for_query_message())
    })

    let missing_response = expect_error_async(() => {
      missing_client.copy_in("COPY missing FROM STDIN")
    })
    guard missing_response is ClientError::UnexpectedMessage(message) else {
      fail("expected missing CopyInResponse error")
    }
    assert_eq(message, "expected CopyInResponse")
  })
}

///|
async test "copy in abort is best effort and idempotent" {
  @async.with_task_group(group => {
    let shared = copy_test_shared(Ref(None))
    let client : Client = { shared, }

    group.spawn_bg(() => {
      let request = shared.requests.get()
      guard request.copy_input is Some(input) else {
        fail("expected copy input queue")
      }
      request.responses.put(copy_test_copy_in_response_message([]))

      match input.get() {
        Fail(message) => assert_eq(message, copy_fail_bytes("stop now"))
        _ => fail("expected copy fail")
      }

      request.responses.put(copy_test_error_response_message("copy aborted"))
      request.responses.put(copy_test_ready_for_query_message())
    })

    let sink = client.copy_in("COPY abort FROM STDIN")
    sink.abort(message="stop now")
    sink.abort(message="ignored")

    let finish_after_abort = expect_error_async(() => sink.finish())
    guard finish_after_abort is ClientError::Closed(message) else {
      fail("expected closed sink after abort")
    }
    assert_eq(message, "copy sink already finished")
  })
}

///|
async test "copy in startup cancellation aborts and releases its permit" {
  @async.with_task_group(group => {
    let shared = copy_test_shared(Ref(Some(group)))
    let client : Client = { shared, }
    let request_started : @async.Queue[Unit] = Queue(kind=Unbounded)
    let release_response : @async.Queue[Unit] = Queue(kind=Unbounded)

    group.spawn_bg(() => {
      let request = shared.requests.get()
      guard request.copy_input is Some(input) else {
        fail("expected copy input queue")
      }
      request_started.put(())
      release_response.get()
      request.responses.put(copy_test_copy_in_response_message([]))
      match input.get() {
        Fail(message) => assert_eq(message, copy_fail_bytes("COPY abandoned"))
        _ => fail("expected cancellation to abort COPY")
      }
      request.responses.put(copy_test_error_response_message("copy abandoned"))
      request.responses.put(copy_test_ready_for_query_message())
    })

    let copier = group.spawn(allow_failure=true, () => {
      ignore(client.copy_in("COPY cancelled FROM STDIN"))
    })
    request_started.get()
    copier.cancel()
    let _ = copier.wait() catch { _ => () }
    release_response.put(())

    let next = shared.operation_gate.acquire()
    next.release()
  })
}

///|
async test "client copy out collects chunks and remembers wire formats" {
  @async.with_task_group(group => {
    let shared = copy_test_shared(Ref(None))
    let client : Client = { shared, }

    group.spawn_bg(() => {
      let request = shared.requests.get()
      guard request.kind is Messages else { fail("expected messages request") }
      request.responses.put(copy_test_copy_out_response_message([0, 1]))
      request.responses.put(copy_test_copy_data_message(b"row1\n"))
      request.responses.put(copy_test_copy_data_message(b"row2\n"))
      request.responses.put(copy_test_copy_done_message())
      request.responses.put(copy_test_command_complete_message("COPY 2"))
      request.responses.put(copy_test_ready_for_query_message())
    })

    let stream = client.copy_out("COPY test TO STDOUT")
    assert_true(stream.formats == [Text, Binary])
    assert_true(stream.collect() == [b"row1\n", b"row2\n"])
    assert_true(stream.next() is None)
  })
}

///|
async test "client copy out detach drains in background and terminal errors surface" {
  @async.with_task_group(group => {
    let shared = copy_test_shared(Ref(Some(group)))
    let client : Client = { shared, }

    group.spawn_bg(() => {
      let request = shared.requests.get()
      request.responses.put(copy_test_copy_out_response_message([]))
      request.responses.put(copy_test_copy_data_message(b"discard"))
      request.responses.put(copy_test_copy_done_message())
      request.responses.put(copy_test_command_complete_message("COPY 1"))
      request.responses.put(copy_test_ready_for_query_message())
    })

    let detached = client.copy_out("COPY detached TO STDOUT")
    detached.detach()

    let detached_result = expect_error_async(() => detached.next())
    guard detached_result is ClientError::Closed(message) else {
      fail("expected detached stream error")
    }
    assert_eq(message, "copy out stream already detached")
  })

  @async.with_task_group(group => {
    let shared = copy_test_shared(Ref(None))
    let client : Client = { shared, }

    group.spawn_bg(() => {
      let request = shared.requests.get()
      request.responses.put(copy_test_copy_out_response_message([]))
      request.responses.put(copy_test_error_response_message("copy failed"))
      request.responses.put(copy_test_ready_for_query_message())
    })

    let stream = client.copy_out("COPY broken TO STDOUT")
    let failed = expect_error_async(() => stream.next())
    guard failed is ClientError::Database(err) else {
      fail("expected terminal copy out database error")
    }
    assert_eq(err.message, "copy failed")
  })
}

///|
async test "client copy helpers reject unexpected messages and finish empty streams" {
  @async.with_task_group(group => {
    let shared = copy_test_shared(Ref(None))
    let client : Client = { shared, }

    group.spawn_bg(() => {
      let request = shared.requests.get()
      guard request.kind is CopyIn else { fail("expected COPY IN request") }
      request.responses.put(copy_test_row_description_message())
    })

    let startup_result = expect_error_async(() => {
      client.copy_in("COPY invalid FROM STDIN")
    })
    guard startup_result is ClientError::UnexpectedMessage(message) else {
      fail("expected unexpected COPY IN startup response")
    }
    assert_eq(message, "unexpected copy-in response")
  })

  let finish_responses : @async.Queue[@backend.Message] = Queue(kind=Unbounded)
  finish_responses.put(copy_test_copy_done_message())
  finish_responses.put(copy_test_command_complete_message("COPY 0"))
  finish_responses.put(copy_test_ready_for_query_message())
  let finished_stream : CopyOutStream = {
    control: test_control(None),
    responses: finish_responses,
    permit: None,
    formats: [],
    database_error: None,
    detached: false,
    detached_done: None,
    finished: false,
  }
  finished_stream.finish()
  assert_true(finished_stream.finished)
  finished_stream.detach()
}

///|
async test "client copy out drains retain SQL errors and reject unexpected messages" {
  let completed_stream : CopyOutStream = {
    control: test_control(None),
    responses: Queue(kind=Unbounded),
    permit: None,
    formats: [],
    database_error: None,
    detached: false,
    detached_done: None,
    finished: true,
  }
  completed_stream.drain_discard()

  let finished_error_stream : CopyOutStream = {
    control: test_control(None),
    responses: Queue(kind=Unbounded),
    permit: None,
    formats: [],
    database_error: Some(copy_test_database_error("copy already failed")),
    detached: false,
    detached_done: None,
    finished: true,
  }
  finished_error_stream.drain_discard()
  let finished_error = expect_error_async(() => finished_error_stream.finish())
  guard finished_error is ClientError::Database(err) else {
    fail("expected finish to surface stored database error")
  }
  assert_eq(err.message, "copy already failed")

  let draining_responses : @async.Queue[@backend.Message] = Queue(
    kind=Unbounded,
  )
  draining_responses.put(copy_test_error_response_message("copy drain failed"))
  draining_responses.put(copy_test_ready_for_query_message())
  let draining_stream : CopyOutStream = {
    control: test_control(None),
    responses: draining_responses,
    permit: None,
    formats: [],
    database_error: None,
    detached: false,
    detached_done: None,
    finished: false,
  }
  draining_stream.drain_discard()
  let draining_error = expect_error_async(() => draining_stream.finish())
  guard draining_error is ClientError::Database(err) else {
    fail("expected finish to surface drained database error")
  }
  assert_eq(err.message, "copy drain failed")
  assert_true(draining_stream.finished)

  let next_responses : @async.Queue[@backend.Message] = Queue(kind=Unbounded)
  next_responses.put(copy_test_row_description_message())
  let next_stream : CopyOutStream = {
    control: test_control(None),
    responses: next_responses,
    permit: None,
    formats: [],
    database_error: None,
    detached: false,
    detached_done: None,
    finished: false,
  }
  let next_error = expect_error_async(() => next_stream.next())
  guard next_error is ClientError::UnexpectedMessage(message) else {
    fail("expected unexpected copy-out response")
  }
  assert_eq(message, "unexpected copy out response")

  let discard_responses : @async.Queue[@backend.Message] = Queue(kind=Unbounded)
  discard_responses.put(copy_test_row_description_message())
  let discard_stream : CopyOutStream = {
    control: test_control(None),
    responses: discard_responses,
    permit: None,
    formats: [],
    database_error: None,
    detached: false,
    detached_done: None,
    finished: false,
  }
  let discard_error = expect_error_async(() => discard_stream.drain_discard())
  guard discard_error is ClientError::UnexpectedMessage(message) else {
    fail("expected unexpected detached copy-out response")
  }
  assert_eq(message, "unexpected copy out response")
}

///|
async test "response helpers drain simple query and close sequences" {
  let simple_responses : @async.Queue[@backend.Message] = Queue(kind=Unbounded)
  simple_responses.put(copy_test_row_description_message())
  simple_responses.put(copy_test_data_row_message(Some(b"ok")))
  simple_responses.put(copy_test_command_complete_message("SELECT 1"))
  simple_responses.put(copy_test_ready_for_query_message())
  assert_eq(drain_simple_query(simple_responses), "SELECT 1")

  let close_responses : @async.Queue[@backend.Message] = Queue(kind=Unbounded)
  close_responses.put(copy_test_close_complete_message())
  close_responses.put(copy_test_ready_for_query_message())
  drain_close_response(close_responses)

  assert_eq(rows_affected("INSERT 0 7"), 7)
  assert_eq(rows_affected("BEGIN"), 0)
  assert_eq(join_clauses(["READ ONLY", "DEFERRABLE"]), "READ ONLY DEFERRABLE")
}
