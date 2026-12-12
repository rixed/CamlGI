(* File: CamlGI.ml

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

open CgiCommon
open CgiTypes
open Printf
module Cookie = CgiCookie

module Request =
struct
  type t = request

  let gateway r = r.gateway
  let role r = r.role

  let metavar r name =
    try Hashtbl.find r.metavars name with Not_found -> ""

  let path_info r = metavar r "PATH_INFO"
  let protocol r = String.uppercase_ascii (metavar r "SERVER_PROTOCOL")
  let remote_addr r = metavar r "REMOTE_ADDR"
  let server_name r = metavar r "SERVER_NAME"
  let http_host r = metavar r "HTTP_HOST"
  let server_port r =
    try int_of_string(metavar r "SERVER_PORT") with _ -> 80
  let server_software r = metavar r "SERVER_SOFTWARE"

  let accept r = metavar r "HTTP_ACCEPT"
  let accept_charset r = metavar r "HTTP_ACCEPT_CHARSET"
  let accept_encoding r = metavar r "HTTP_ACCEPT_ENCODING"
  let auth r = metavar r "AUTH_TYPE"
  let user r = metavar r "REMOTE_USER"
  let user_agent r = metavar r "HTTP_USER_AGENT"

  let print_string r s = r.print_string s
  let prerr_string r s = r.prerr_string s

  let flush r =
    if r.abort then raise Abort;
    r.flush ()
end


(* Generate a suitable random number (32 hex digits) for use in random
   cookies, session IDs, etc.  These numbers are supposed to be very
   hard to predict.  *)
let random_sessionid =
  if Sys.file_exists "/dev/urandom" then begin
    fun () ->
      let s = Bytes.create 32 (* local => thread safe *) in
      let chan = open_in_bin "/dev/urandom" in
      for i = 0 to 15 do
        let b = input_byte chan in
        let i2 = 2 * i in
        Bytes.set s i2 (char_of_hex(b lsr 4));
        Bytes.set s (i2 + 1) (char_of_hex (b land 0x0F))
      done;
      close_in chan;
      s
  end
  else begin
    Random.self_init();
    fun () ->
      let s = Bytes.create 32 in
      for i = 0 to 7 do
        let b = Random.int 0x10000
        and i4 = 4 * i in
        Bytes.set s i4 (char_of_hex (b land 0xF));
        let b = b lsr 4 in
        Bytes.set s (i4 + 1) (char_of_hex (b land 0xF));
        let b = b lsr 4 in
        Bytes.set s (i4 + 2) (char_of_hex (b land 0xF));
        Bytes.set s (i4 + 3) (char_of_hex(b lsr 4))
      done;
      s
  end



(* cgi object
 **********************************************************************
 * The fact that it is a CGI or a fast CGI is hidden by the object.
 *)

class type template =
object
  method output : (string -> unit) -> unit
end

let set_cookie_header = "Set-Cookie"

let cookie_header r ?cookie ?(cookies=[]) cookie_cache =
  let cookies =
    match cookie with None -> cookies | Some c -> c :: cookies in
  let headers =
    if cookie_cache then [] else
      [ "Cache-control", "no-cache=\"set-cookie\"";
        (* For HTTP/1.0 proxies along the way.  Cache-control directives
           override this for HTTP/1.1.  *)
        "Expires", "Thu, 1 Jan 1970 00:00:00 GMT";
        "Pragma", "no-cache" ] in
  List.fold_left (fun headers (c : Cookie.cookie) ->
    (set_cookie_header, c#to_string) :: headers
  ) headers cookies

let print_headers r headers =
  List.iter (fun (n, v) ->
    r.print_string(sprintf "%s: %s\r\n" n v)
  ) headers;
  r.print_string "\r\n"

class cgi r =
  let cheader =
    try Hashtbl.find r.metavars "HTTP_COOKIE" with Not_found -> "" in
  let cookies = Cookie.parse cheader in
  let log =
    match r.gateway with
    | CGI _ -> CgiStd.log
    | FCGI _ -> r.prerr_string (* Date and executable name already
                                  provided by FCGI handler *)
  in
object(self)

  method header ?(content_type="text/html") ?content_length ?content_disposition
    ?cookie ?cookies ?(cookie_cache=false) ?(extra=[]) ?(status=200) ?err_msg () =
    if r.abort then raise Abort;
    if r.header_emitted_with_status = None then begin
      let err_msg =
        match err_msg with Some m -> m | None -> std_error_msg status in
      let headers = cookie_header r ?cookie ?cookies cookie_cache in
      let headers = List.rev_append extra headers in
      let headers =
        [ "Content-Length", Option.map string_of_int content_length;
          "Content-Disposition", content_disposition;
          "Content-Type", Some content_type;
          "Status", Some (sprintf "%03d %s" status err_msg) ] |>
        List.fold_left (fun headers (n, v) -> match v with
          | None -> headers
          | Some v -> (n, v) :: headers
        ) headers in
      print_headers r headers;
      r.header_emitted_with_status <- Some status;
    end

  method template : 'a. ?content_type:string -> ?cookie:Cookie.cookie ->
    ?cookies:Cookie.cookie list -> ?cookie_cache:bool ->
    (#template as 'a) -> unit =
    fun ?content_type ?cookie ?cookies ?(cookie_cache=false) template ->
      self#header ?content_type ?cookie ?cookies ();
      template#output (fun s -> r.print_string s)

  method exit : 'a. unit -> 'a = (fun () -> raise Exit)

  method redirect : 'a. ?cookie:Cookie.cookie ->
    ?cookies:Cookie.cookie list -> ?cookie_cache:bool -> string -> 'a
    = fun ?cookie ?cookies ?(cookie_cache=false) url ->
      let headers = cookie_header r ?cookie ?cookies cookie_cache in
      let headers = ("Location", url) :: headers in (* FIXME *)
      print_headers r headers;
      raise(HttpError cHTTP_MOVED_TEMPORARILY)

  method url () =
    if r.abort then raise Abort;
    try Hashtbl.find r.metavars "SCRIPT_NAME"
    with Not_found -> ""

  method param name =
    if r.abort then raise Abort;
    Hashtbl.find r.params name

  method param_all name =
    if r.abort then raise Abort;
    Hashtbl.find_all r.params name

  method param_exists name =
    if r.abort then raise Abort;
    try  ignore (self#param name); true
    with Not_found -> false

  method param_true name =
    try  let str = self#param name in str <> "" && str <> "0"
    with Not_found -> false

  method params =
    if r.abort then raise Abort;
    Hashtbl.fold (fun k v l -> (k,v) :: l) r.params []

  method body = r.body

  method content_type = r.content_type

  method is_multipart =
    if r.abort then raise Abort;
    (Hashtbl.length r.uploads > 0)

  method upload name =
    if r.abort then raise Abort;
    Hashtbl.find r.uploads name

  method upload_all name =
    if r.abort then raise Abort;
    Hashtbl.find_all r.uploads name

  method cookie name =
    if r.abort then raise Abort;
    List.find (fun cookie -> cookie#name = name) cookies

  method cookies =
    if r.abort then raise Abort;
    cookies

  method log fmt : unit = ksprintf log fmt

  method request = r
end


module Args =
struct
  (* We will not use [parse_query_range] because the user may not
     expect the query string to be overwritten.  In order not to copy
     the entire query string (which may be big), we will split it
     first. *)
  let parse qs =
    let key_val = rev_split '&' qs in
    let split s =
      try
        let i = String.index s '=' in
        let b = Bytes.of_string s in
        decode_range b 0 i,
        decode_range b (succ i) (Bytes.length b)
      with
        Not_found ->
          let b = Bytes.of_string s in
          decode_range b 0 (Bytes.length b), "" in
    List.rev_map split key_val


  let make bindings =
    let encode (key, value) = encode key ^ "=" ^ encode value in
    String.concat "&" (List.map encode bindings)
end



(* Registering scripts
 ***********************************************************************)

type cgi_type =
  | CGI_std        (* Standard CGI *)
  | CGI_socket        (* FastCGI -- Unix sockets *)
  | CGI_pipe        (* FastCGI -- Win named pipes *)

(* Test whether the script is used as fastcgi. *)
let cgi_type() =
  match Sys.os_type with
  | "Unix" | "Cygwin" ->
      begin
        try let _ = Unix.getpeername CgiFast.fcgi_listensock in CGI_std
        with
        | Unix.Unix_error(Unix.ENOTCONN, _, _) -> CGI_socket
        | Unix.Unix_error(_, _, _) -> CGI_std
      end
  | "Win32" ->
      begin
        try let _ = Unix.getenv "REQUEST_METHOD" in CGI_std
        with Not_found -> CGI_pipe
      end
  | os -> failwith("Unsupported platform: " ^ os)


let no_fork f req = f req

(* FIXME: post_max unused *)
let establish_server ?(max_conns=1) ?(max_reqs=1) ?sockaddr
    ?(post_max=Sys.max_string_length) ?(allow_body_in_get=true)
    (f : connection -> unit) =
  match sockaddr with
  | None ->
      begin match cgi_type() with
      | CGI_std ->
          (* Normal CGI -- prepare a single request *)
          f { fd = Some Unix.stdin;
              fd_lock = Mutex.create ();
              fd_users = 0;
              max_conns = 1;
              max_reqs = 1;
              handle_requests = CgiStd.handle_request;
              requests = Hashtbl.create 0;
              allow_body_in_get;
            }
      | CGI_socket ->
          CgiFast.establish_server_socket ~max_conns ~max_reqs ~allow_body_in_get
            CgiFast.fcgi_listensock f
      | CGI_pipe ->
          CgiFast.establish_server_pipe ~max_conns:1 ~max_reqs ~allow_body_in_get
            CgiFast.fcgi_listensock f
      end

  | Some sockaddr ->
      (* FastCGI on a distant machine, listen on the given socket. *)
      let sock =
        Unix.socket (Unix.domain_of_sockaddr sockaddr) Unix.SOCK_STREAM 0 in
      Unix.setsockopt sock Unix.SO_REUSEADDR true;
      Unix.bind sock sockaddr;
      CgiFast.establish_server_socket ~max_conns ~max_reqs ~allow_body_in_get sock f


let handle_requests ?(fork=no_fork) f conn =
  conn.handle_requests fork f conn

let register_script ?sockaddr f =
  establish_server ~max_conns:1 ~max_reqs:1 ?sockaddr
    (fun conn -> conn.handle_requests no_fork f conn)
