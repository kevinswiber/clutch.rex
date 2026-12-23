---@meta
-- LuaLS type stubs for Rex's Lua API.
-- Source: https://www.superlogical.com/rex/docs/reference/lua
-- tools/update-rex-meta.sh lists what a Rex has that isn't here, and the reverse.
--
-- Rex 1.1.0-preview.3 also has `bit`, `utf8`, `buffer`, `string.pack`, `string.unpack`,
-- `table.move`, `table.pack` and `table.unpack`. They have no stubs on purpose: Rex 1.0.1 doesn't
-- have them, so LuaLS has to keep rejecting them (tests/fixtures/rex_types.lua.in).

---@class RexContext
---@field session_id? string
---@field block_id? string
---@field client_id? string
---@field origin string
---@field server? string

---@class RexAction
---@field name string Lowercase letters, digits, and underscores.
---@field title string
---@field description? string
---@field category? string
---@field keywords? string
---@field args? table Argument types (`string`, `number?`, ...) or a JSON Schema.
---@field repeats? boolean
---@field run fun(ctx: RexContext, args: table): any

---@class RexBinding
---@field key string
---@field mode? string
---@field action? string
---@field fn? function
---@field args? table
---@field source string

---@class RexMode
---@field name string
---@field exclusive boolean
---@field source string

---@class RexModeOptions
---@field exclusive? boolean

---@class RexBindingFilter
---@field key? string
---@field mode? string
---@field action? string

---@alias RexUIReason "cancelled"|"timeout"|"no_client"|"unsupported"|"busy"|"failed"

---@class RexUIInputOptions
---@field title string
---@field placeholder? string
---@field value? string
---@field confirm? string
---@field timeout? number Seconds; default 300, max 3600.

---@class RexUIPickItem
---@field id string
---@field title? string
---@field subtitle? string
---@field icon? string
---@field detail? string
---@field selected? boolean

---@class RexUIPickOptions: RexUIInputOptions
---@field items (string|RexUIPickItem)[]
---@field multiple? boolean
---@field allow_other? boolean

---@class RexExecCommonOptions
---@field cwd? string
---@field env? table<string, string|false>
---@field clear_env? boolean
---@field timeout? number
---@field text? boolean

---@class RexExecOptions: RexExecCommonOptions
---@field stdin? string
---@field stdout? false
---@field stderr? false
---@field detach? nil Only rex.exec.start can detach a command.

---@class RexExecStartOptions: RexExecCommonOptions
---@field stdin? string|true `true` keeps stdin open.
---@field stdout? false|fun(chunk: string)
---@field stderr? false|fun(chunk: string)
---@field detach? boolean

---@class RexExecResult
---@field code integer
---@field ok boolean
---@field stdout string
---@field stderr string
---@field signal? string
---@field timed_out boolean

---@class RexExecHandle
---@field pid integer
local RexExecHandle = {}

---@param seconds? number
---@return RexExecResult? result
---@return string? error
function RexExecHandle:wait(seconds) end

---@param data string
---@return true? ok
---@return string? error
function RexExecHandle:write(data) end

function RexExecHandle:close_stdin() end

---@param signal? string|integer
function RexExecHandle:kill(signal) end

---@return boolean
function RexExecHandle:running() end

---@class RexExecSessionOptions
---@field cwd? string
---@field block? string|RexBlockHandle
---@field env? table<string, string|false>
---@field interactive? boolean
---@field timeout? number Seconds; default 10.
---@field max_bytes? integer

---@class RexExecSessionResult
---@field code integer
---@field ok boolean
---@field output string
---@field timed_out boolean
---@field truncated boolean

---@class RexExec
---@overload fun(argv: string[], opts?: RexExecOptions): RexExecResult?, string?
local RexExec = {}

---@param argv string[]
---@param opts? RexExecStartOptions
---@return RexExecHandle? handle
---@return string? error
function RexExec.start(argv, opts) end

---@param argv string[]
---@param opts? RexExecSessionOptions
---@return RexExecSessionResult? result
---@return string? error
function RexExec.session(argv, opts) end

-- Not in the Lua reference (rex 1.1.0-preview.2). Rex 1.0.1 doesn't have it.
---The `PATH` of the user's login shell, which has places the server's own `PATH` may miss.
---@return string? path
---@return string? error
function RexExec.login_path() end

---@class RexTimer
local RexTimer = {}
function RexTimer:cancel() end
---@return boolean
function RexTimer:active() end

---A block handle. `b:method(args)` calls the block's method of that name. A handle from
---`rex.block(target, creator)` has the creator's own class, such as `RexTerminalBlock`, in which
---those methods are typed. One from `rex.block(target, { type = creator })` needs a `---@cast`.
---@class RexBlockHandle
---@field id string
---@field session_id string
---@field [string] fun(self: RexBlockHandle, args?: table): table?, string?
local RexBlockHandle = {}

---@param args? table
---@return table? result
---@return string? error
function RexBlockHandle:close(args) end

---@param ev table
---@return boolean delivered
function RexBlockHandle:event(ev) end

---@param name string
---@param args? table
---@return table? result
---@return string? error
function RexBlockHandle:call(name, args) end

-- Not in the Lua reference (rex 1.1.0-snapshot.3518), which only has the creator's name.
---@class RexBlockOptions
---@field type? string The creator's full name, such as `com.superlogical.terminal`.
---@field session? string|RexBlockHandle Where to look the target up. Not with a handle as the target.

---@class RexBlockCallTarget
---@field block_id? string|RexBlockHandle Defaults to the current block.
---@field session_id? string

-- What `rex` and `rex.server(label)` both have. `rex_methods.lua` adds a type of `call` for each
-- server method, one of `block` for each creator, and one of `RexBlock.call` for each block method.
-- `rex.block` is a table that can be called, so it has both of the types below.
---@class RexCaller
---@field call fun(method: string, args?: table): table?, string?
---@field block fun(target?: string|RexBlockHandle, options?: string|RexBlockOptions): RexBlockHandle?, string?
---@field block RexBlock

---@class RexBlock: function
---@field call fun(creator: string, method: string, args?: table): table?, string?

-- `rex.session.<method>` and `rex.client.<method>` are declared in `rex_methods.lua` too, which
-- tools/rex_meta.lua generates from the server's API description.

---@class RexSession

---@class RexClient
local RexClient = {}

---@param name string
---@param args? table
function RexClient.queue(name, args) end

---@class RexLayoutSpec
---@field flavor string
---@field options? table
---@field label? string

---@class RexLayout
local RexLayout = {}

---@param spec RexLayoutSpec
---@return table
function RexLayout.block(spec) end

---@param ratio number
---@param a table
---@param b table
---@return table
function RexLayout.horizontal(ratio, a, b) end

---@param ratio number
---@param a table
---@param b table
---@return table
function RexLayout.vertical(ratio, a, b) end

---@class RexUI
local RexUI = {}

---@param opts RexUIInputOptions
---@return string? text
---@return RexUIReason? reason
---@return string? detail
function RexUI.input(opts) end

---@param opts RexUIPickOptions
---@return string|string[]|{text: string}|nil selection
---@return RexUIReason? reason
---@return string? detail
function RexUI.pick(opts) end

---@class RexJSON
---What `keep_null` puts where the JSON has null. It is true in a condition, and `rex.json.encode`
---writes it as `null`. Rex 1.0.1 and 1.1.0-preview.2 don't have it.
---@field null userdata
local RexJSON = {}

---@param value any
---@param opts? {indent: boolean?}
---@return string? json
---@return string? error
function RexJSON.encode(value, opts) end

-- `mark_arrays` and `rex.json.array` aren't in the Lua reference (rex 1.1.0-preview.2).
-- Rex 1.0.1 has neither.
---@class RexJSONDecodeOptions
---@field mark_arrays? boolean Mark each array with `rex.json.array`, so an empty one is encoded as `[]` again.
---Put `rex.json.null` wherever the JSON has null. Without it an object loses the member and an
---array closes up. Not before 1.1.0-preview.3.
---@field keep_null? boolean

---@param text string
---@param opts? RexJSONDecodeOptions
---@return any value
---@return string? error
function RexJSON.decode(text, opts) end

---Mark a table as an array and return it, so that `rex.json.encode` writes an empty one as `[]`
---and not as `{}`. Without a table it returns a new one. Raises for anything else.
---@generic T: table
---@param value? T
---@return T
function RexJSON.array(value) end

-- Not in the Lua reference (rex 1.1.0-preview.2). Rex 1.0.1 has no `rex.fs`. All of it works while
-- the config loads. What is described here was measured on macOS and Linux, not on Windows. What
-- 1.1.0-preview.3 added (`remove`, `symlink` and the options) was measured on macOS only.
--
-- Since 1.1.0-preview.3 a Lua block plugin has it too. There, as a plugin's file loaded and in a
-- block's method, a relative path raised, and `read` refused a 3 GiB file as `too large` but read
-- one of 64 MiB. The changelog limits each call to 250 ms and keeps `draw` off the disk. Neither
-- was tried.
--
-- A function that fails returns nil and `PATH: reason`, with no code. "Not found" is the reason
-- when nothing is there, and also for a link whose target is gone. A path that is empty or isn't a
-- string raises. So does a relative one in `init.lua`, while it loads and in an action. In a script
-- it is relative to the directory the script runs in. An option that Rex doesn't know is ignored,
-- with a warning since 1.1.0-preview.3 and without a word before.

---@class RexFsStat
---@field kind "file"|"directory"|"other"|"link" `other`: FIFO, socket, device. `link`: `follow = false`.
---@field size integer
---@field mtime number Seconds since 1970, with a fraction.
---@field executable boolean Whether anyone may run the file, which isn't whether you may (`test -x`). False for a directory.

---@class RexFsEntry
---@field name string The name as it is on disk: it can hold a newline, or bytes that aren't UTF-8.
---@field kind "file"|"directory"|"other"|"link" For a link, what it leads to. `link` when that can't be told: the target is gone, can't be reached, or is the link itself.
---@field link? true Set for a link.

---@class RexFs
local RexFs = {}

---@class RexFsStatOptions
---@field follow? boolean False describes a link itself and not what it leads to. True by default.

---What is at `path`. Follows links: a link whose target is gone is "not found", and one that leads
---to itself is another error. With `follow = false` (not before 1.1.0-preview.3) both are a `link`,
---whose `size` is the length of the path it holds. A path that ends in `/` is followed anyway.
---@param path string
---@param opts? RexFsStatOptions
---@return RexFsStat? stat
---@return string? error
function RexFs.stat(path, opts) end

---Whether something is at `path`. Follows links as `stat` does: false for a link whose target is
---gone. Nil and an error when Rex can't tell, for example for a link that leads to itself.
---@param path string
---@return boolean? exists
---@return string? error
function RexFs.exists(path) end

---What is in a directory, sorted by name, hidden names included. Follows a link given as `path`.
---It needs only the right to read the directory, so an entry it lists may be one `stat` can't reach.
---@param path string
---@return RexFsEntry[]? entries
---@return string? error
function RexFs.list(path) end

---@class RexFsMkdirOptions
---Fail with `already exists` when anything has the name, a link whose target is gone included.
---Missing parents are still created. Not before 1.1.0-preview.3.
---@field exclusive? boolean

---Create a directory, with its parents, like `mkdir -p`. Without `exclusive` it also returns true
---when the directory is already there, so it can't tell which of two callers made it. With it,
---eight scripts that raced for 400 names made each one once.
---@param path string
---@param opts? RexFsMkdirOptions
---@return true? ok
---@return string? error
function RexFs.mkdir(path, opts) end

-- Not in the Lua reference (rex 1.1.0-preview.3). Rex 1.0.1 and 1.1.0-preview.2 have neither
-- `remove` nor `symlink`.

---Remove one file, link or empty directory. A directory with something in it is `not empty`, and
---no option changes that. A link is removed and what it leads to stays, also when `path` ends in
---`/`. A file without write permission is removed. It returns true when nothing is there, and also
---for a path under a file.
---@param path string
---@return true? ok
---@return string? error
function RexFs.remove(path) end

---Create the link `link`, which holds `target` as given: it may be relative, or lead nowhere.
---Anything already named `link` is `already exists`, and a missing parent is `not found`.
---@param target string
---@param link string
---@return true? ok
---@return string? error
function RexFs.symlink(target, link) end

---Read a whole file. A script read one of 64 MiB. A Lua block plugin has a size limit, described
---above. Anything but a regular file is an error, and a FIFO isn't waited on.
---@param path string
---@return string? data
---@return string? error
function RexFs.read(path) end

---Write a whole file. It replaces the file, so another hard link keeps the old content. Through a
---link it replaces the target and keeps the link. It doesn't create missing parents.
---@param path string
---@param data string
---@return true? ok
---@return string? error
function RexFs.write(path, data) end

---The absolute path with no links in it. An error when nothing is there.
---@param path string
---@return string? path
---@return string? error
function RexFs.realpath(path) end

---@return string? path
---@return string? error
function RexFs.home_dir() end

---The directory of the config file, also in an action. Nil in a script.
---@return string?
function RexFs.script_dir() end

-- Not in the Lua reference (rex 1.1.0-preview.2). Rex 1.0.1 has neither `rex.text` nor `rex.time`.

---@class RexText
local RexText = {}

---How many terminal cells `text` takes. The characters of an escape sequence are counted too.
---@param text string
---@return integer cells
function RexText.width(text) end

---Add spaces at the end until `text` takes `width` cells. Longer text stays as it is.
---@param text string
---@param width integer
---@return string
function RexText.pad(text, width) end

---Cut `text` at the end so that it takes at most `width` cells, `ellipsis` included.
---@param text string
---@param width integer
---@param ellipsis? string What to put where it was cut; nothing by default.
---@return string
function RexText.truncate(text, width, ellipsis) end

---`truncate`, but cut at the start.
---@param text string
---@param width integer
---@param ellipsis? string
---@return string
function RexText.truncate_left(text, width, ellipsis) end

---Break `text` into lines of at most `width` cells, at spaces where it can.
---@param text string
---@param width integer
---@return string[] lines
function RexText.wrap(text, width) end

---@class RexTime
local RexTime = {}

---Seconds since 1970, with a fraction.
---@return number
function RexTime.now() end

---Seconds from a point that means nothing by itself, for measuring how long something takes.
---@return number
function RexTime.monotonic() end

---An RFC 3339 time in UTC, such as `1970-01-01T00:00:00Z`. There is no other format.
---@param seconds number
---@return string? text
---@return string? error
function RexTime.format(seconds) end

---The seconds since 1970 of an RFC 3339 time, which needs a date, a time and an offset.
---@param text string
---@return number? seconds
---@return string? error
function RexTime.parse(text) end

-- Not in the Lua reference (rex 1.1.0-preview.2). Rex 1.0.1 doesn't have it.
---@class RexLockHandle
local RexLockHandle = {}

---Let the lock go. Doing it twice is no error.
function RexLockHandle:release() end

---Take the lock called `name`, or return nil and `busy` when it is held. It never waits. Two
---scripts that ran at once both got the same lock, so it isn't one between processes.
---@class RexLock
---@overload fun(name: string): RexLockHandle?, "busy"?

-- Not in the Lua reference (rex 1.1.0-preview.3). Rex 1.0.1 and 1.1.0-preview.2 don't have
-- `rex.profile`.

---@class RexProfileStartOptions
---@field interval? number Seconds between samples, more than zero; 0.001 by default.

---@class RexProfileLine
---@field source string
---@field line integer
---@field samples integer

---@class RexProfileFunction
---@field source string
---@field line integer Where the function starts; 0 for the file's own code.
---@field name string
---@field self integer Samples in the function's own code.
---@field total integer Samples with what it called.

---`tostring` gives it as text.
---@class RexProfileReport
---@field duration number Seconds.
---@field interval number
---@field samples integer
---@field dropped integer
---@field lines RexProfileLine[]
---@field functions RexProfileFunction[]

---@class RexProfileCallback
---@field block_type string
---@field callback string Such as `methods.save`.
---@field calls integer
---@field errors integer
---@field timeouts integer
---@field max number Seconds.
---@field total number Seconds.

---@class RexProfile
local RexProfile = {}

---Start sampling which lines of Lua run. Raises when a profile is already running.
---@param opts? RexProfileStartOptions
function RexProfile.start(opts) end

---End the profile. Nil when none was running.
---@return RexProfileReport?
function RexProfile.stop() end

---How often each callback of a Lua block plugin ran, and how long it took. Empty in `init.lua` and
---in a script.
---@return RexProfileCallback[]
function RexProfile.callbacks() end

---@class RexMatcher

---@class RexMatchOptions
---@field prefix? string

---@class RexCallableMatcher: RexMatcher
---@overload fun(opts?: RexMatchOptions): RexMatcher

---@class RexMatch
---@field uuid RexCallableMatcher
---@field id RexCallableMatcher
---@field name RexCallableMatcher
---@field any RexMatcher
local RexMatch = {}

---@param dir string
---@return RexMatcher
function RexMatch.under(dir) end

---@class RexHostSpec
---@field label string
---@field endpoints? string[]
---@field endpoint? string
---@field id? string
---@field icon? string

-- Not in the Lua reference (rex 1.0.2-snapshot.3383). `module` came with 1.1.0-preview.2.
---@class RexPluginSpec
---@field name string
---@field command? string[] The program, as an absolute path, then its arguments.
---@field module? string A Lua module on `package.path` to run instead of a program.
---@field env? table<string, string>
---@field settings? table
---@field enabled? boolean
---@field auto_update? boolean

-- An entry has a program or a module: Rex ignores one with both or neither.

---@class RexProgramPluginSpec: RexPluginSpec
---@field command string[]
---@field module? nil

---@class RexModulePluginSpec: RexPluginSpec
---@field command? nil
---@field module string

---@class RexPlugin
---@overload fun(spec: RexProgramPluginSpec|RexModulePluginSpec)
local RexPlugin = {}

---@param name string
---@return table? result
---@return string? error
function RexPlugin.restart(name) end

---@class RexServer: RexCaller
---@field session RexSession

---@class Rex: RexCaller
---@field exec RexExec
---@field session RexSession
---@field client RexClient
---@field layout RexLayout
---@field ui RexUI
---@field json RexJSON
---@field fs RexFs
---@field text RexText
---@field time RexTime
---@field lock RexLock
---@field profile RexProfile
---@field match RexMatch
---@field plugin RexPlugin
---@field args? table Script only.
---@field session_id? string Script only.
---@field block_id? string Script only.
---@field client_id? string Script only.
rex = {}

-- Key bindings

---@param key string
---@param action string|fun(ctx: RexContext, ev: {keybinding: string, prefix: string[]?}): boolean?
---@param args? table
function rex.bind(key, action, args) end

---@param key string|RexBinding|{mode: string}
---@param target? string|function
---@return integer removed
function rex.unbind(key, target) end

---@param name string
---@param options? RexModeOptions
function rex.mode(name, options) end

---@param filter? RexBindingFilter
---@return RexBinding[]
function rex.bindings(filter) end

---@return RexMode[]
function rex.modes() end

-- Actions

---@param action RexAction
function rex.action(action) end

---@param name string
---@param args? table
---@return any result
---@return string? error
function rex.invoke(name, args) end

-- Events (scripts only, `rex.sleep` apart)

---@param event string
---@param handler fun(ctx: RexContext, ev: table)
function rex.on(event, handler) end

---@param event string
---@param filter? table|fun(ev: table, ctx: RexContext): boolean
---@param timeout? number
---@return table|nil ev
---@return RexContext|"timeout" ctx
function rex.wait(event, filter, timeout) end

---Pause a script. Since 1.1.0-preview.2 it is in `init.lua` too, where it pauses the action that
---calls it, and does nothing but warn while the file loads. On 1.0.1 it is nil there.
---@param seconds number
function rex.sleep(seconds) end

-- Not in the Lua reference (rex 1.1.0-preview.2). Rex 1.0.1 doesn't have it.
---The seconds left before Rex stops the config load or the action. `math.huge` in a script.
---@return number
function rex.time_left() end

---@param code? integer
function rex.stop(code) end

-- Hosts and other servers

---@param spec RexHostSpec
function rex.host(spec) end

---@return string[]
function rex.servers() end

---@param label string
---@return RexServer
function rex.server(label) end

-- Settings

---@param key string
---@param value boolean|number|string|table|RexMatcher
function rex.set(key, value) end

-- Timers (scripts only, `rex.after` apart)

---Since 1.1.0-preview.2 it is in `init.lua` too. On 1.0.1 it is nil there.
---@param seconds number
---@param fn fun(ctx: RexContext)
---@return RexTimer
function rex.after(seconds, fn) end

---@param seconds number
---@param fn fun(ctx: RexContext)
---@return RexTimer
function rex.every(seconds, fn) end

-- Logging

---@param level_or_message string `debug`, `info`, `warn`, or `error`; or the message.
---@param message? string
function rex.log(level_or_message, message) end
