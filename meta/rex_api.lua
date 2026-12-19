---@meta
-- LuaLS type stubs for Rex's Lua API.
-- Source: https://www.superlogical.com/rex/docs/reference/lua
-- tools/update-rex-meta.sh lists what a Rex has that isn't here, and the reverse.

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
local RexJSON = {}

---@param value any
---@param opts? {indent: boolean?}
---@return string? json
---@return string? error
function RexJSON.encode(value, opts) end

---@param text string
---@return any value
---@return string? error
function RexJSON.decode(text) end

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

-- Not in the Lua reference (rex 1.0.2-snapshot.3383).
---@class RexPluginSpec
---@field name string
---@field command string[] The program, as an absolute path, then its arguments.
---@field env? table<string, string>
---@field settings? table
---@field enabled? boolean
---@field auto_update? boolean

---@class RexPlugin
---@overload fun(spec: RexPluginSpec)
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

-- Events (scripts only)

---@param event string
---@param handler fun(ctx: RexContext, ev: table)
function rex.on(event, handler) end

---@param event string
---@param filter? table|fun(ev: table, ctx: RexContext): boolean
---@param timeout? number
---@return table|nil ev
---@return RexContext|"timeout" ctx
function rex.wait(event, filter, timeout) end

---@param seconds number
function rex.sleep(seconds) end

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

-- Timers (scripts only)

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
