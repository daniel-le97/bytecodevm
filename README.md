# zlox — A Lox dialect with actors, async I/O, and records

A register-based bytecode VM for a Lox-family scripting language, extended with **Erlang-style process concurrency**, **async TCP networking** via libxev, and **record-based data structures**. Built in Zig.

## Quick start

```bash
zig build                    # compile
zig build run -- script.lox  # run a script
zig build fixtures           # validate all test files
```

## Language overview

### Values

| Type      | Example          | Notes                   |
| --------- | ---------------- | ----------------------- |
| `number`  | `42`, `3.14`     | 64-bit float            |
| `boolean` | `true`, `false`  |                         |
| `string`  | `"hello"`        | Immutable               |
| `nil`     | `nil`            | Null sentinel           |
| record    | `{ x: 3, y: 4 }` | Field-accessed hash map |

### Variables & functions

```lox
var a = 1;                  // mutable, rebindable
var b;                      // initialized to nil
a = a + 1;

fun add(x, y) { return x + y; }
print(add(1, 2));           // 3

// closures
fun makeAdder(n) {
  fun add(x) { return x + n; }
  return add;
}
var add5 = makeAdder(5);
print(add5(3));             // 8
```

### Control flow

```lox
if (x > 0) { print(x); } else { print(0); }

while (i < 5) { i = i + 1; }

for (var i = 0; i < 5; i = i + 1) { print(i); }

break;   // exit loop
continue; // next iteration
```

### Operators

Arithmetic: `+` `-` `*` `/` — `+` also concatenates strings.  
Comparison: `<` `<=` `>` `>=` `==` `!=`  
Logical: `and` `or` `!` — short-circuiting.

```lox
print(1 < 2);       // true
print("a" == "a");  // true
print(false or 42); // 42
```

## Records (struct replacement)

Lightweight field-accessed objects. No classes, no inheritance, no method tables — methods are regular function-valued fields.

```lox
var p = { x: 3, y: 4 };
print(p.x);             // 3
p.x = 5;                // mutate

fun mag(p) { return sqrt(p.x * p.x + p.y * p.y); }

// Constructor via plain function
fun Point(x, y) { return { x: x, y: y }; }

// Method-style call (sets `this` = receiver)
var obj = { greet: fun() { print(this.x); } };
obj.greet();

// Composition over inheritance — explicit delegation
fun makeB(v) { return { a: makeA(v + 1) }; }
fun bLabel(b) { return aLabel(b.a) + "B"; }
```

## Error handling: `try`

The `try` keyword crashes the current process if the expression is `nil`. This is the **"let it crash"** philosophy — supervisors handle restarts.

```lox
var listener = try tcpListen(8080);   // crash if nil
var conn = try receive();              // crash if nil
```

## Process concurrency (Erlang/Elixir style)

Lightweight actor-model processes with message passing, linking, and supervision.

```lox
fun worker(n) {
  var msg = receive();      // block until message arrives
  print(msg);
  return n * 2;
}

var pid = spawn(worker, 21);
send(pid, "hello");
var result = await(pid);    // 42

print(self());              // PID of current process
yield();                    // voluntarily yield to scheduler
abort(pid);                 // kill a process
tryReceive();               // non-blocking receive → nil if empty
```

### Linking & supervision

```lox
link(pid);                                  // bidirectional crash propagation
process_flag("trap_exit", true);            // receive exit signals as messages

// supervised spawn — auto-restarts on crash
supervise_opt(worker, "permanent");         // always restart
supervise_opt(worker, "transient");         // restart only on crash
supervise_opt(worker, "temporary");         // never restart
supervise_opt(worker, "max=5");             // max 5 restarts
```

## TCP networking (async)

All TCP operations are **non-blocking** — they start the operation and return `nil` immediately. The result arrives in the process's mailbox and is retrieved via `receive()`.

```lox
fun echoClient() {
  tcpConnect("127.0.0.1", 8080);
  var conn = try receive();           // wait for connection handle

  tcpWrite(conn, "ping");
  var ok = try receive();             // true

  tcpRead(conn, 1024);
  var data = try receive();           // string or nil on close

  tcpClose(conn);
}

// server
var listener = try tcpListen(8080);
spawn(echoClient);
tcpAccept(listener);
var conn = try receive();             // wait for accepted connection
```

## Modules

```lox
// mylib.lox
module mylib;
fun greet(n) { return "hi " + n; }

// main.lox
import "mylib.lox";
print(mylib.greet("alice"));  // "hi alice"
```

## Build & test

```bash
zig build                       # build the zlox binary
zig build run -- script.lox     # run a script
zig build run -- --validate foo.lox  # parse-only validation
zig build fixtures              # validate all tests/*.lox
zig build test                  # run Zig unit tests
```

## Native function reference

| Function                  | Returns      | Description                        |
| ------------------------- | ------------ | ---------------------------------- |
| `print(v)`                | nil          | Print value to stdout              |
| `clock()`                 | number       | Current time (seconds)             |
| `spawn(fn, args...)`      | number       | Create process, returns PID        |
| `await(pid)`              | value        | Wait for process to finish         |
| `self()`                  | number       | Current process PID                |
| `yield()`                 | nil          | Yield to scheduler                 |
| `abort(pid)`              | bool         | Kill a process                     |
| `send(pid, msg)`          | bool         | Send message to process            |
| `receive()`               | value        | Blocking receive from mailbox      |
| `tryReceive()`            | value or nil | Non-blocking receive               |
| `link(pid)`               | bool         | Bidirectional process link         |
| `process_flag(flag, val)` | nil          | Set process options                |
| `supervise_opt(fn, opts)` | number       | Supervised spawn                   |
| `sleep(ms)`               | nil          | Non-blocking sleep                 |
| `tcpListen(port)`         | number       | Create TCP listener                |
| `tcpConnect(host, port)`  | nil          | Async connect (result via receive) |
| `tcpAccept(handle)`       | nil          | Async accept (result via receive)  |
| `tcpRead(handle, n)`      | nil          | Async read (result via receive)    |
| `tcpWrite(handle, data)`  | nil          | Async write (result via receive)   |
| `tcpClose(handle)`        | nil          | Close TCP handle                   |
| `isError(v)`              | bool         | True if value is a string          |
