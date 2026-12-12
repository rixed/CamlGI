(* File: CgiFast.ml

   Objective Caml Library for writing (F)CGI programs.

   Copyright (C) 2004

     Christophe Troestler
     email: Christophe.Troestler@umh.ac.be
     WWW: http://www.umh.ac.be/math/an/software/

   This library is free software; you can redistribute it and/or
   modify it under the terms of the GNU Lesser General Public License
   version 2.1 as published by the Free Software Foundation, with the
   special exception on linking described in file LICENSE.

   This library is distributed in the hope that it will be useful, but
   WITHOUT ANY WARRANTY; without even the implied warranty of
   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the file
   LICENSE for more details.
*)

(* FastCGI protocol (version 1) according to the specification found
   at http://www.fastcgi.com/devkit/doc/fcgi-spec.html

   The code is thread safe. *)

open CgiCommon
open CgiTypes

let debug = false

let fcgi_version = '\001'
let fcgi_listensock = Unix.stdin

(* Values for type component of FCGI_Header *)
let fcgi_begin_request = '\001'
let fcgi_abort_request = '\002'
let fcgi_end_request   = '\003'
let fcgi_params        = '\004'
let fcgi_stdin         = '\005'
let fcgi_stdout        = '\006'
let fcgi_stderr        = '\007'
let fcgi_data          = '\008'
let fcgi_get_values        = '\009'
let fcgi_get_values_result = '\010'
let fcgi_unknown_type      = '\011'

(* Mask for flags component of FCGI_BeginRequestBody *)
let fcgi_keep_conn = 0x1

(* Get the list of valid IP addresses for the Web server or [] if not set. *)
let fcgi_web_server_addrs =
  try
    let addrs = rev_split ',' (Unix.getenv "FCGI_WEB_SERVER_ADDRS") in
    List.map Unix.inet_addr_of_string addrs
  with
    Not_found | Failure _ -> []


type record = {
  version : int;
  ty : char;
  rec_id : int;
  data : bytes;
}

(* Values for protocolStatus component of FCGI_EndRequestBody *)
type protocol_status =
  | REQUEST_COMPLETE
  | CANT_MPX_CONN
  | OVERLOADED
  | UNKNOWN_ROLE


(* Output functions
 ***********************************************************************)

(* Retry as long as there are no errors: *)
let rec write fd buf ofs len =
  let s = Unix.single_write fd buf ofs len in
  if s < len then write fd buf (ofs + s) (len - s)

(* [output ty fd id s ofs len] send on [fd] for a request [id], a
   record of type [ty] whose data is the substring [s.[ofs .. ofs +
   len - 1]] where [len <= 65535].  [ty] can be [fcgi_stdout],
   [fcgi_stderr], [fcgi_get_values_result] or [fcgi_unknown_type]. *)
let output ty fd id s ofs len =
  let padding_len = 8 - len mod 8 in
  (* Rumor has it that some FCGI clients expect 8 bytes alignment *)
  let r = Bytes.create 8 in
  Bytes.set r 0 fcgi_version;
  Bytes.set r 1 ty;
  Bytes.set r 2 (Char.chr (id lsr 8));
  Bytes.set r 3 (Char.chr(id land 255)); (* requestId *)
  Bytes.set r 4 (Char.chr(len lsr 8));
  Bytes.set r 5 (Char.chr(len land 255)); (* contentLength *)
  Bytes.set r 6 (Char.chr(padding_len));
  if debug then
    Printf.eprintf "CamlGI: Output 8+%d+%d bytes into fd %d\n%!" len padding_len (Obj.magic fd);
  write fd r 0 8;
  write fd s ofs len;
  write fd r 0 padding_len (* Padding (garbage) *)

(* [output_string_unsafe ty fd id s] send on [fd] for a request [id], a
   record of type [ty] whose data is [s].  It is assumed that
   [Bytes.length s <= 65535]. *)
let output_string_unsafe ty fd id s =
  output ty fd id (Bytes.of_string s) 0 (String.length s)

(* [output_string ty fd id s] does the same as [output_string_unsafe]
   except that empty strings are not outputted (they would close the
   stream) and strings longer than 65535 bytes are sent in several
   records. *)
let output_string =
  let rec send_range out s ofs len =
    if len <= 0xFFFF then out s ofs len
    else begin
      out s ofs 0xFFFF;
      send_range out s (ofs + 0xFFFF) (len - 0xFFFF)
    end in
  fun ty fd id s ->
    if Bytes.length s > 0 then send_range (output ty fd id) s 0 (Bytes.length s)


let send_end_request fd id status exit_code =
  let r = Bytes.create 16 in
  Bytes.set r 0 fcgi_version;
  Bytes.set r 1 fcgi_end_request;
  Bytes.set r 2 (Char.chr(id lsr 8));
  Bytes.set r 3 (Char.chr(id land 255)); (* requestId *)
  Bytes.set r 4 '\000';
  Bytes.set r 5 '\008'; (* contentLength = 8 *)
  Bytes.set r 6 '\000'; (* no padding *)
  Bytes.set r 11 (Char.chr(exit_code land 255)); (* appStatus (4 bytes) *)
  let exit_code = exit_code lsr 8 in
  Bytes.set r 10 (Char.chr(exit_code land 255));
  let exit_code = exit_code lsr 8 in
  Bytes.set r 9 (Char.chr(exit_code land 255));
  Bytes.set r 8 (Char.chr(exit_code lsr 8));
  Bytes.set r 12 (Char.unsafe_chr(match status with
                            | REQUEST_COMPLETE -> 0
                            | CANT_MPX_CONN ->    1
                            | OVERLOADED ->       2
                            | UNKNOWN_ROLE ->     3)); (* protocolStatus *)
  if debug then
    Printf.eprintf "CamlGI: Send 16 bytes on fd %d ending req id %d, exit code %d\n%!" (Obj.magic fd) id exit_code;
  write fd r 0 16

let send_unknown_type fd t =
  let r = Bytes.create 16 in
  Bytes.set r 0 fcgi_version;
  Bytes.set r 1 fcgi_unknown_type;
  Bytes.set r 2 '\000';
  Bytes.set r 3 '\000'; (* requestId = 0 *)
  Bytes.set r 4 '\000';
  Bytes.set r 5 '\008'; (* contentLength = 8 *)
  Bytes.set r 6 '\000'; (* no padding *)
  Bytes.set r 8 t; (* type *)
  write fd r 0 16

let set_length4 s ofs n =
  (* 4 bytes encoding of the length [n] *)
  Bytes.set s (ofs+3) (Char.unsafe_chr(n land 0xFF));
  let n = n lsr 8 in
  Bytes.set s (ofs+2) (Char.unsafe_chr(n land 0xFF));
  let n = n lsr 8 in
  Bytes.set s (ofs+1) (Char.unsafe_chr(n land 0xFF));
  Bytes.set s ofs (Char.chr((n lsr 8) lor 0x80))

(* [lengths_of_key_val k v] returns a string encoding the lengths
   of the key-value pair [(k,v)] according to fcgi spec: 3.4
   Name-Value Pairs. *)
let lengths_of_key_val k v =
  let klen = String.length k
  and vlen = String.length v in
  if klen < 128 then
    if vlen < 128 then begin
      String.init 2 (function
        | 0 -> Char.chr klen
        | _ -> Char.chr vlen)
    end
    else begin
      let s = Bytes.create 5 in
      Bytes.set s 0 (Char.chr klen);
      set_length4 s 1 vlen;
      Bytes.to_string s
    end
  else
    if vlen < 128 then begin
      let s = Bytes.create 5 in
      set_length4 s 0 klen;
      Bytes.set s 4 (Char.chr vlen);
      Bytes.to_string s
    end
    else begin
      let s = Bytes.create 8 in
      set_length4 s 0 klen;
      set_length4 s 4 vlen;
      Bytes.to_string s
    end

(* Input functions
 ***********************************************************************)

let rec really_read_aux fd buf ofs len =
  if len <= 0 then invalid_arg "really_read_aux";
  let r = Unix.read fd buf ofs len in
  if debug then
    Printf.eprintf "CamlGI: Read %d/%d bytes from fd %d\n%!" r len (Obj.magic fd);
  if r = 0 then raise Client_closed;
  if r < len then really_read_aux fd buf (ofs + r) (len - r)

let really_read fd len =
  let buf = Bytes.create len in
  if len > 0 then really_read_aux fd buf 0 len;
  buf

(* Padding is at most 256 bytes long and we do not care about thread
   safety (since we read garbage anyway), so we hoist the buffer
   outside the function. *)
let padding_buffer = Bytes.create 256
let rec read_padding fd len =
  if len > 0 then begin
    let r = Unix.read fd padding_buffer 0 len in
    if r = 0 then raise Client_closed;
    read_padding fd (len - r)
  end


(* [input_record fd] returns the next record from the socket [fd]. *)
let input_record fd =
  let header = really_read fd 8 in
  let version = Char.code(Bytes.get header 0)
  and id =  Char.code(Bytes.get header 2) lsl 8 + Char.code(Bytes.get header 3)
  and len = Char.code(Bytes.get header 4) lsl 8 + Char.code(Bytes.get header 5)
  and padding = Char.code(Bytes.get header 6) in
  if debug then
    Printf.eprintf "CamlGI: input_record header %d of length %d for id %d from fd %d\n%!"
      (Char.code (Bytes.get header 1)) len id (Obj.magic fd);
  let data = really_read fd len in
  read_padding fd padding;
  { version = version;
    ty = Bytes.get header 1;
    rec_id = id;
    data = data }


(* [get_length data ofs] returns the length at offset [ofs] encoded
   according to the Name-Value Pairs specs or raise [Failure].  It is
   assumed that [0 <= ofs < Bytes.length s]. *)
let get_length data ofs =
  let b = Char.code(Bytes.get data ofs) in
  if b lsr 7 = 0 then
    (b, ofs + 1)
  else begin
    if ofs + 3 >= Bytes.length data then failwith "add_params";
    let b2 = Char.code(Bytes.get data (ofs + 1))
    and b1 = Char.code(Bytes.get data (ofs + 2))
    and b0 = Char.code(Bytes.get data (ofs + 3)) in
    (((b land 0x7F) lsl 24) + (b2 lsl 16) + (b1 lsl 8) + b0, ofs + 4)
  end

(* [add_params h data] adds to the hash [h] the key-value pairs
   contained in [data].  The keys are uppercased (CGI/1.1 says they
   must be treated case insensitively).

   @raise Failure if the key or val lengths exceed the length of the
   string [data]. *)
let add_params =
  let rec add data ofs datalen h =
    if ofs < datalen then begin
      let namelen, ofs = get_length data ofs in
      if ofs >= datalen then failwith "add_params";
      let valuelen, ofs = get_length data ofs in
      let ofs_value = ofs + namelen in
      let ofs_next = ofs_value + valuelen in
      if  ofs_next > datalen then failwith "add_params";
      let name = String.uppercase_ascii (Bytes.sub_string data ofs namelen) in
      Hashtbl.add h name (Bytes.sub_string data ofs_value valuelen);
      add data ofs_next datalen h
    end in
  fun h data -> add data 0 (Bytes.length data) h


(* Management Record Types
 ***********************************************************************)

let add_key_val buf k v =
  Buffer.add_string buf (lengths_of_key_val k v);
  Buffer.add_string buf k;
  Buffer.add_string buf v

let handle_get_values fd record ~max_conns ~max_reqs ~multiplex =
  let vars = Hashtbl.create 3 in
  (try add_params vars record.data
   with Failure _ -> ());
  let buf = Buffer.create 80 in
  if Hashtbl.mem vars "FCGI_MAX_CONNS" then
    add_key_val buf "FCGI_MAX_CONNS" (string_of_int max_conns);
  if Hashtbl.mem vars "FCGI_MAX_REQS" then
    add_key_val buf "FCGI_MAX_REQS" (string_of_int max_reqs);
  if Hashtbl.mem vars "FCGI_MPXS_CONNS" then
    add_key_val buf "FCGI_MPXS_CONNS" (if multiplex then "1" else "0");
  output_string_unsafe fcgi_get_values_result fd 0 (Buffer.contents buf)




(* Dealing with a given connection
 ***********************************************************************)

module Connection =
struct
  let with_lock m f =
    Mutex.lock m;
    Fun.protect ~finally:(fun () -> Mutex.unlock m) f

  (* Return [Some (f fd)], or [None] if the connection is closed.
     The file descriptor is really closed only when its last user is
     done with it. *)
  let use_fd conn f =
    let acquire () =
      if conn.fd <> None then conn.fd_users <- conn.fd_users + 1;
      conn.fd
    and release fd () =
      conn.fd_users <- conn.fd_users - 1;
      if conn.fd = None && conn.fd_users = 0 then begin
        if debug then
          Printf.eprintf "CamlGI: Closing fd %i\n%!" (Obj.magic fd);
        try Unix.close fd with Unix.Unix_error _ -> ()
      end in
    match with_lock conn.fd_lock acquire with
    | None -> None
    | Some fd ->
        Fun.protect ~finally:(fun () -> with_lock conn.fd_lock (release fd))
          (fun () -> Some (f fd))

  let with_fd conn f =
    use_fd conn f |> ignore

  let flush_stream ~and_close fd id fcgi_stream buf_name buf =
    if debug then
      Printf.eprintf "CamlGI: Flushing %d bytes from %s\n%!"
        (Buffer.length buf) buf_name;
    let bytes = Buffer.to_bytes buf in
    output_string fcgi_stream fd id bytes;
    Buffer.clear buf;
    if and_close then
      (* FCGI protocol mandates an empty record to close the stream: *)
      output_string_unsafe fcgi_stream fd id ""

  let add_request conn id version role flags =
    if Hashtbl.mem conn.requests id then
      (* Previous request still exist, cannot accept a new one! *)
      raise Ignore_record
    else begin
      let stdout = Buffer.create 16384
      and stderr = Buffer.create 4096
      and access = Mutex.create () in
      (* The thread handling the request prints and flushes while the one
         handling the connection may flush, hence [access]: *)
      let flush () =
        with_lock access (fun () ->
          with_fd conn (fun fd ->
            flush_stream ~and_close:false fd id fcgi_stdout "stdout" stdout)) in
      Hashtbl.add conn.requests id
        { role = role;
          gateway = FCGI version;
          metavars = Hashtbl.create 18;
          params = Hashtbl.create 10;
          body = Bytes.empty;
          content_type = "";
          is_multipart = false;
          uploads = Hashtbl.create 1;
          print_string = (fun s ->
            with_lock access (fun () -> Buffer.add_string stdout s));
          prerr_string = (fun s ->
            with_lock access (fun () -> Buffer.add_string stderr s));
          flush;
          header_emitted_with_status = None;
          access = access;
          stdout = stdout;
          stderr = stderr;
          (* FCGI management *)
          id = id;
          keep_conn = flags land fcgi_keep_conn <> 0;
          status = Get_params;
          buf = Buffer.create 0xFFFF;
          abort = false;
        }
    end

  (* Try to flush all outputs -- but do not insist if it is locked by
     a thread processing a request. *)
  let try_flush conn =
    with_fd conn (fun fd ->
      Hashtbl.iter (fun id req ->
        if Mutex.try_lock req.access then begin
          Fun.protect ~finally:(fun () -> Mutex.unlock req.access)
            (fun () ->
              flush_stream ~and_close:false fd id fcgi_stdout "stdout" req.stdout;
              flush_stream ~and_close:false fd id fcgi_stderr "stderr" req.stderr)
        end
      ) conn.requests)

  let free_request conn id =
    Hashtbl.remove conn.requests id

  (* Flush and close output streams, then free the resources.  We
     suppose the process handling this request has ended so it will not
     try to perform writes. *)
  let close_request conn id =
    with_fd conn (fun fd ->
      let req = Hashtbl.find conn.requests id in
      (* The thread handling the connection may be in [try_flush]: *)
      with_lock req.access (fun () ->
        flush_stream ~and_close:true fd id fcgi_stdout "stdout" req.stdout;
        flush_stream ~and_close:true fd id fcgi_stderr "stderr" req.stderr);
      free_request conn id)

  (* Send the error message [err_msg] and free the request. *)
  let close_request_error conn req errn err_msg =
    if req.header_emitted_with_status = None then
      req.print_string(Printf.sprintf
                         "Status: %i %s\r\nContent-Type: text/html\r\n\r\n"
                         errn err_msg);
    let email =
      try Hashtbl.find req.metavars "SERVER_ADMIN"
      with Not_found ->
        try Unix.getenv "SERVER_ADMIN" (* win32 set this env var *)
        with Not_found -> "webmaster@" ^ (Unix.gethostname()) in
    req.print_string(error_html errn err_msg email);
    close_request conn req.id

  (* No new use of the file descriptor is possible after this.  The
     shutdown interrupts the threads blocked on it. *)
  let close_no_error conn =
    with_fd conn (fun fd ->
      with_lock conn.fd_lock (fun () -> conn.fd <- None);
      try Unix.shutdown fd Unix.SHUTDOWN_ALL
      with Unix.Unix_error _ -> ())

  let abort_all conn =
    Hashtbl.iter (fun _id r -> r.abort <- true) conn.requests
end


(* [handle_request_error conn f request] apply [f] to [request] and
   handle the exceptions launched by [f] in a protocol dependent way
   (meant to be used as [request.handle_error f request]). *)
let handle_request_error conn f request =
  let exit_code =
    try
      f request;
      Connection.close_request conn request.id;
      0
    with
    | Exit ->
        (match request.header_emitted_with_status with
        | None ->
            request.print_string "Status: 204 No Response\r\n\r\n";
            0
        | Some status ->
            let is_error = status >= 500 in
            if is_error then 1 else 0)
    | Abort ->
        request.prerr_string "Exception \"Abort\" not caught.";
        Connection.close_request_error conn request cHTTP_PARTIAL_CONTENT
          "Script aborted";
        1
    | HttpError e ->
        request.prerr_string("Exception \"HttpError("
                             ^ string_of_int e ^ ")\".");
        Connection.close_request_error conn request e
          ("HTTP Error " ^ string_of_int e);
        1
    | e ->
        request.prerr_string("Uncaught exception " ^ Printexc.to_string e);
        Connection.close_request_error conn request
          cHTTP_INTERNAL_SERVER_ERROR "Internal Server Error";
        1 in
  Connection.with_fd conn (fun fd ->
    send_end_request fd request.id REQUEST_COMPLETE exit_code);
  if not request.keep_conn then begin
    (* Hopefully, when we have to close the connection, there will
       be only one request sent. *)
    if debug then Printf.eprintf "CamlGI: Not keeping the connection\n%!";
    Connection.close_no_error conn
  end



(* Listen to incoming records on [fd] and build requests from them.
   It is the responsibility of this function to manage multiplexed
   connections and to distribute incoming data.  *)
let handle_requests fork f conn =
  let handle_record record =
    begin match record.ty with
    | '\001' -> (* BEGIN_REQUEST ------------------------------------- *)
        if Bytes.length record.data <> 8 then raise Ignore_record;
        if Hashtbl.length conn.requests < conn.max_reqs then
          let role =
            Char.code(Bytes.get record.data 0) lsl 8 + Char.code(Bytes.get record.data 1)
          and flags = Char.code(Bytes.get record.data 2) in
          begin match role with
          | 1 -> Connection.add_request conn record.rec_id record.version
              Responder flags
          | 2 -> Connection.add_request conn record.rec_id record.version
              Authorizer flags
          | 3 -> Connection.add_request conn record.rec_id record.version
              Filter flags
          | _ -> (* Rejecting this request that has an unknown role. *)
              Connection.with_fd conn (fun fd ->
                send_end_request fd record.rec_id UNKNOWN_ROLE cHTTP_OK)
          end
        else (* More requests than specified. *)
          Connection.with_fd conn (fun fd ->
            send_end_request fd record.rec_id OVERLOADED cHTTP_OK)

    | '\002' -> (* ABORT_REQUEST ------------------------------------- *)
        let request =
          try Hashtbl.find conn.requests record.rec_id
          with Not_found (* non existing req *) -> raise Ignore_record in
        if request.status <> Handler_launched then begin
          (* The request is not complete, this library frees it. *)
          Connection.free_request conn record.rec_id;
          Connection.with_fd conn (fun fd ->
            send_end_request fd record.rec_id REQUEST_COMPLETE cHTTP_OK);
        end
        else (* The spec says that the return code should be truly from
                the application.  So we just set a flag in the request
                that every CGI method will first check so that it raises
                [Abort] if true -- thus the CGI program can deal with it. *)
          request.abort <- true

    | '\004' -> (* FCGI_PARAMS --------------------------------------- *)
        let request =
          try Hashtbl.find conn.requests record.rec_id
          with Not_found (* non existing req *) -> raise Ignore_record in
        if request.status <> Get_params then raise Ignore_record;
        if Bytes.length record.data > 0 then
          try add_params request.metavars record.data
          with Failure _ ->
            Connection.close_request_error conn request cHTTP_BAD_REQUEST
              "Wrong length of FCGI_PARAMS"
        else begin
          (* PARAMS stream closed *)
          match request.role with
          | Authorizer ->
              request.status <- Handler_launched;
              fork (handle_request_error conn f) request (* launch *)
          | Responder ->
              let qs = metavar_string request "QUERY_STRING" in
              parse_query (Bytes.of_string qs) request.params;
              (* Check whether the params are enough to launch the cgi *)
              let rmethod = metavar_string request "REQUEST_METHOD" in
              begin match String.uppercase_ascii rmethod with
              | "GET" | "HEAD" ->
                  if debug then
                    Printf.eprintf "CamlGI: handle_record: method %S, allow_body_in_get: %b\n%!"
                      rmethod conn.allow_body_in_get ;
                  if conn.allow_body_in_get then
                    request.status <- Get_stdin
                  else begin
                    request.status <- Handler_launched; (* => STDIN ignored *)
                    fork (handle_request_error conn f) request (* launch *)
                  end
              | "POST" -> request.status <- Get_stdin
              | "PUT"
              | "DELETE"
              | "OPTIONS"
              | "TRACE"
              | _ ->
                  Connection.close_request_error conn request
                    cHTTP_METHOD_NOT_ALLOWED
                    ("Unsupported REQUEST_METHOD: " ^ rmethod)
              end
          | Filter -> request.status <- Get_stdin
        end

    | '\005' -> (* FCGI STDIN ---------------------------------------- *)
        let request =
          try Hashtbl.find conn.requests record.rec_id
          with Not_found (* non existing req *) -> raise Ignore_record in
        if request.status <> Get_stdin then raise Ignore_record;
        if Bytes.length record.data > 0 then
          (* FIXME: add max length check *)
          Buffer.add_bytes request.buf record.data
        else
          (* stdin stream closed -- process it according to CGI/1.1 *)
          let len = metavar_int request "CONTENT_LENGTH" ~default:0 in
          if Buffer.length request.buf <> len then
            Connection.close_request_error conn request cHTTP_BAD_REQUEST
              "CONTENT_LENGTH <> length STDIN data"
          else begin
            parse_post_data (Buffer.to_bytes request.buf) request;
            Buffer.clear request.buf; (* for DATA now *)
            match request.role with
            | Authorizer -> assert false (* never has status = Get_stdin *)
            | Responder ->
                request.status <- Handler_launched;
                fork (handle_request_error conn f) request (* launch *)
            | Filter -> request.status <- Get_data
          end

    | '\008' -> (* DATA -- only for the filter role ------------------ *)
        let request =
          try Hashtbl.find conn.requests record.rec_id
          with Not_found (* non existing req *) -> raise Ignore_record in
        if request.status <> Get_data then raise Ignore_record;
        if Bytes.length record.data > 0 then
          Buffer.add_bytes request.buf record.data
        else begin
          (* data stream closed -- process it *)
          let len = metavar_int request "FCGI_DATA_LENGTH" ~default:0 in
          if Buffer.length request.buf <> len then begin
            Buffer.clear request.buf;
            raise Ignore_record;
          end;
          fork (handle_request_error conn f) request (* launch *)
        end

    | '\009' -> (* GET_VALUES -- handled by this library ------------- *)
        Connection.with_fd conn (fun fd ->
          handle_get_values fd record ~max_conns:conn.max_conns
            ~max_reqs:conn.max_reqs ~multiplex:(conn.max_reqs > 1))

    | _ -> (* UNKNOWN_TYPE ------------------------------------------- *)
        Connection.with_fd conn (fun fd ->
          send_unknown_type fd record.ty)
    end;
    Connection.try_flush conn;
  in
  let rec loop () =
    match Connection.use_fd conn input_record with
    | None -> ()
    | Some record ->
        (try handle_record record with Ignore_record -> ());
        loop () in
  try loop ()
  with
  | Client_closed ->
      (* TODO: Cancel the worker thread *)
      if debug then Printf.eprintf "CamlGI: Client closed the connection!\n%!";
      Connection.abort_all conn ;
      Connection.close_no_error conn
  | Unix.Unix_error(_, _, _) as e ->
      (* TODO: Cancel the worker thread *)
      if debug then
        Printf.eprintf "CamlGI: Error on socket %s: %s\n%!"
          (match conn.fd with None -> "None" | Some fd -> string_of_int (Obj.magic fd))
          (Printexc.to_string e);
      Connection.abort_all conn ;
      Connection.close_no_error conn
      (* Likely the connection has been closed, by the server or by us
         to signify a end-of-request.  (Still, we are not sure, so we
         try to close it again.)  The CGI script must not end, just
         wait for the next connection. *)



(* Establish server
 ***********************************************************************)

let establish_server_socket sock ~max_conns ~max_reqs ~allow_body_in_get
    (f:connection -> unit) =
  Unix.listen sock max_conns;
  while true do
    let fd, server = Unix.accept sock in
    if debug then
      Printf.eprintf "CamlGI: Accepting new connection on fd %d\n%!" (Obj.magic fd);
    (* If [fcgi_web_server_addrs] is set, the connection must come from
       one of the specified IP addesses, if not one closes the
       connection immediately. (3.2 Accepting Transport Connections) *)
    match server with
    | Unix.ADDR_UNIX _ ->
        if fcgi_web_server_addrs = []
        then f { fd = Some fd;
                 fd_lock = Mutex.create ();
                 fd_users = 0;
                 max_conns = max_conns;
                 max_reqs = max_reqs;
                 handle_requests = handle_requests;
                 requests = Hashtbl.create max_reqs;
                 allow_body_in_get
               }
        else Unix.close fd (* Connection refused *)
    | Unix.ADDR_INET(addr,_) ->
        if fcgi_web_server_addrs = [] || List.mem addr fcgi_web_server_addrs
        then f { fd = Some fd;
                 fd_lock = Mutex.create ();
                 fd_users = 0;
                 max_conns = max_conns;
                 max_reqs = max_reqs;
                 handle_requests = handle_requests;
                 requests = Hashtbl.create max_reqs;
                 allow_body_in_get
               }
        else Unix.close fd (* Connection refused *)
  done

(* Under M$win, the web server communicates with a FCGI script that it
   launches by means of a named pipe [fd] (contrarily to the spec).
   The requests are all sent through that pipe.  Thus there is a
   single connection. *)
let establish_server_pipe fd ~max_conns ~max_reqs ~allow_body_in_get
    (f:connection -> unit) =
  f { fd = Some fd;
      fd_lock = Mutex.create ();
      fd_users = 0;
      max_conns = max_conns;
      max_reqs = max_reqs;
      handle_requests = handle_requests;
      requests = Hashtbl.create max_reqs;
      allow_body_in_get
    }


(* If the socket connection is closed on the client end, the SIGPIPE
   signal will be triggered, aborting the program.  We want to see the
   unix error, so disable the signal (if it exists for the OS). *)
let () =
  try Sys.set_signal Sys.sigpipe Sys.Signal_ignore
  with Invalid_argument _ -> ()

let () =
  try Sys.set_signal Sys.sigterm (Sys.Signal_handle(fun _ -> exit 0))
  with Invalid_argument _ -> ()
