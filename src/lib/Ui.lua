--[[
	Sigma Spy UI - rewritten on top of ImGuiUI (https://github.com/IEnemyFiles/ImGuiUI)

	ImGui is *immediate mode*: nothing here creates Instances. All state lives in plain
	Lua tables and is drawn again every frame from Ui:Frame().

	IMPORTANT rule for this file:
		- ImGui.* draw calls may ONLY run inside Ui:Frame() (they are not thread safe
		  and must stay balanced Begin/End).
		- Button callbacks / anything that can yield (decompile, HTTP, file IO) are
		  pushed through Ui:Defer() so they run AFTER the frame, never in the middle of it.
]]

local Ui = {
	DefaultEditorContent = [=[--[[
	Sigma Spy, written by depso
	Hooks rewritten and many more fixes!

	Discord: https://discord.gg/bkUkm2vSbv
]]]=],
	LogLimit = 100,
	MinEditorBuffer = 65536,
	SeasonLabels = {
		January = "[*] %s [*]",
		February = "[~] %s [~]",
		March = "[+] %s [+]",
		April = "[o] %s [o]",
		May = "[^] %s [^]",
		June = "[#] %s [#]",
		July = "[=] %s [=]",
		August = "[@] %s [@]",
		September = "[%%] %s [%%]",
		October = "[!] %s [!]",
		November = "[&] %s [&]",
		December = "[*] %s [*]"
	},
	Scales = {
		["Mobile"] = {480, 320},
		["Desktop"] = {760, 480},
	},
	DisplayRemoteInfo = {
		"MetaMethod",
		"Method",
		"Remote",
		"CallingScript",
		"IsActor",
		"Id"
	},

	Title = "Sigma Spy",
	RandomSeed = Random.new(tick()),

	--// Log state (plain tables, drawn every frame)
	Logs = {}, -- [RemoteId] = HeaderData
	Groups = {}, -- ordered HeaderData (oldest first)
	FlatLogs = {}, -- ordered log Data (oldest first), used by "No grouping"
	LogQueue = {}, -- NOTE: strong table on purpose (a weak queue silently drops logs)

	--// UI state
	Modals = {},
	Windows = {},
	ConsoleLines = {},
	ConsoleEnabled = true,
}

type table = {
	[any]: any
}

type Log = {
	Remote: Instance,
	Method: string,
	Args: table,
	IsReceive: boolean?,
	MetaMethod: string?,
	OrignalFunc: ((...any) -> ...any)?,
	CallingScript: Instance?,
	CallingFunction: ((...any) -> ...any)?,
	ClassData: table?,
	ReturnValues: table?,
	RemoteData: table?,
	Id: string,
	HeaderData: table,
	ValueSwaps: table,
	Timestamp: number,
	IsExploit: boolean
}

--// Compatibility
local SetClipboard = setclipboard or toclipboard or set_clipboard

--// Modules
local Flags
local Generation
local Process
local Hook
local Config
local Configuration
local Communication
local Files

local ActiveData = nil
local CommChannel

--// ImGui (loaded in Ui:Init, never at require time because this file is
--// also compiled into every Actor and must stay lightweight there)
local G, ImGui, Backend
local ImVec2, ImVec4

local UidCounter = 0
local function NextUid(): string
	UidCounter += 1
	return tostring(UidCounter)
end

local function Bor(...): number
	return bit32.bor(...)
end

--// Text editor object -------------------------------------------------------
--// Wraps an ImGui text buffer (a byte table) with a SetText/GetText API
local Editor = {}
Editor.__index = Editor

function Editor.new(Text: string?): table
	local self = setmetatable({Revision = 0}, Editor)
	self:SetText(Text or "")
	return self
end

function Editor:SetText(Text: string)
	Text = tostring(Text or "")

	--// ImGui needs a fixed capacity, leave headroom for editing
	local Size = math.max(Ui.MinEditorBuffer, #Text * 2 + 4096)

	self.Size = Size
	self.Buffer = ImGui.NewTextBuffer(Text, Size)

	--// A new Revision changes the widget ID so ImGui reloads the buffer
	self.Revision += 1
end

function Editor:GetText(): string
	return ImGui.TextBufferToString(self.Buffer)
end

function Editor:Draw(Label: string, Size)
	local Flags = Bor(G.ImGuiInputTextFlags.AllowTabInput)

	ImGui.PushID(`ed{self.Revision}`)
	ImGui.InputTextMultiline(Label, self.Buffer, self.Size, Size, Flags)
	ImGui.PopID()
end

--// Setup -------------------------------------------------------------------
function Ui:Init(Data)
	local Modules = Data.Modules

	--// Modules
	Flags = Modules.Flags
	Generation = Modules.Generation
	Process = Modules.Process
	Hook = Modules.Hook
	Config = Modules.Config
	Configuration = Modules.Configuration
	Communication = Modules.Communication
	Files = Modules.Files

	self.Services = Data.Services

	self:LoadImGui()
end

function Ui:SetCommChannel(NewCommChannel: BindableEvent)
	CommChannel = NewCommChannel
end

function Ui:SetClipboard(Content: string)
	if not SetClipboard then
		self:ShowModal({"Your executor has no clipboard function (setclipboard)"})
		return
	end
	SetClipboard(Content)
end

function Ui:LoadImGui()
	if G then return end

	local Urls = Configuration.ImGuiUrl and {Configuration.ImGuiUrl} or Configuration.ImGuiUrls
	assert(Urls and #Urls > 0, "Configuration.ImGuiUrls is missing")

	--// Try each source until one downloads AND compiles
	local Errors = {}
	for _, Url in next, Urls do
		local Source = Files:UrlFetch(Url)
		if #Source == 0 then
			table.insert(Errors, `download failed: {Url}`)
			continue
		end

		local Closure, Error = loadstring(Source, "ImGuiUI")
		if not Closure then
			table.insert(Errors, `compile failed ({Url}): {Error}`)
			continue
		end

		local Success, Result = pcall(Closure)
		if Success and typeof(Result) == "table" and Result.ImGui and Result.ImGui_ImplRoblox then
			G = Result
			break
		end
		table.insert(Errors, `bad module ({Url}): {tostring(Result)}`)
	end
	assert(G, `Could not load ImGuiUI:\n{table.concat(Errors, "\n")}`)

	ImGui = G.ImGui
	Backend = G.ImGui_ImplRoblox
	ImVec2 = G.ImVec2
	ImVec4 = G.ImVec4
end

function Ui:GetHiddenParent(): Instance
	--// Configuration.UiParent = "PlayerGui" | "CoreGui" forces a parent (some mobile
	--// executors do not deliver touch input to gethui() containers)
	local Forced = Configuration.UiParent
	if Forced == "PlayerGui" then
		return game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
	elseif Forced == "CoreGui" then
		return self.Services.CoreGui
	end

	if gethui then
		local Success, Parent = pcall(gethui)
		if Success and Parent then return Parent end
	end

	return self.Services.CoreGui
end

function Ui:IsMobile(): boolean
	local Success, Result = pcall(Backend.IsTouchDevice)
	if Success and Result then return true end

	--// Some mobile executors report no touch to the backend, ask Roblox directly
	local UserInputService = game:GetService("UserInputService")
	return UserInputService.TouchEnabled
		and not UserInputService.KeyboardEnabled
		and not UserInputService.MouseEnabled
end

function Ui:StartImGui()
	if self.Started then return end
	self.Started = true

	ImGui.CreateContext()

	local IO = ImGui.GetIO()
	IO.ConfigFlags = Bor(IO.ConfigFlags, G.ImGuiConfigFlags.NavEnableKeyboard)
	ImGui.StyleColorsDark()

	--// Render into a hidden parent so games cannot easily find the GUI
	local Parent = self:GetHiddenParent()
	local Success, Error = pcall(Backend.Init, Parent)
	if not Success then
		warn("[Sigma Spy] ImGui backend failed on the hidden parent, retrying with PlayerGui:", Error)
		Backend.Init()
	end

	--// Touch devices
	local IsMobile = self:IsMobile()
	if IsMobile then
		pcall(Backend.SetupTouchStyle, 1.2)
	end
	self.IsMobileDevice = IsMobile

	self:ConnectKeybinds()

	--// Render loop. Errors are contained so a single bad frame cannot kill the UI
	local FailedFrames = 0
	self.FrameConnection = game:GetService("RunService").Stepped:Connect(function()
		local Success, Error = pcall(self.Frame, self)

		if Success then
			FailedFrames = 0
			return
		end

		FailedFrames += 1
		warn("[Sigma Spy] UI frame error:", Error)

		--// Unbalanced Begin/End cannot be recovered, stop instead of spamming
		if FailedFrames >= 5 then
			self:Shutdown()
		end
	end)
end

function Ui:Shutdown()
	if self.FrameConnection then
		self.FrameConnection:Disconnect()
		self.FrameConnection = nil
	end
	if self.KeybindConnection then
		self.KeybindConnection:Disconnect()
		self.KeybindConnection = nil
	end

	pcall(Backend.Shutdown)
	pcall(ImGui.DestroyContext)
	self.Started = false
end

--// Keybinds (flags with a Keybind field, e.g. Q = Paused, P = UiVisible)
function Ui:ConnectKeybinds()
	local UserInputService = game:GetService("UserInputService")

	self.KeybindConnection = UserInputService.InputBegan:Connect(function(Input, Processed)
		if Input.UserInputType ~= Enum.UserInputType.Keyboard then return end

		--// Do not trigger while typing in a text field
		local IO = ImGui.GetIO()
		if IO.WantTextInput or UserInputService:GetFocusedTextBox() then return end

		--// Keybinds enabled check
		if not Flags:GetFlagValue("KeybindsEnabled") then return end

		for Name, Flag in next, Flags:GetFlags() do
			if Flag.Keybind ~= Input.KeyCode then continue end
			self:SetFlag(Name, not Flag.Value)
		end
	end)
end

function Ui:SetFlag(Name: string, Value)
	local Flag = Flags:GetFlag(Name)
	Flag.Value = Value

	local Callback = Flag.Callback
	if Callback then
		self:Defer(Callback, Flag, Value)
	end
end

--// Runs a function outside of the frame, errors are shown in a modal
function Ui:Defer(Func, ...)
	local Args = table.pack(...)

	task.defer(function()
		local Success, Error = xpcall(Func, function(Message)
			return `{Message}\n{debug.traceback()}`
		end, table.unpack(Args, 1, Args.n))
		if Success then return end

		warn("[Sigma Spy] Error:", Error)
		self:ShowModal({"Sigma Spy error!\n", tostring(Error)})
	end)
end

--// Titles / window handle --------------------------------------------------
function Ui:TurnSeasonal(Text: string): string
	local SeasonLabels = self.SeasonLabels
	local Month = os.date("%B")
	local Base = SeasonLabels[Month]
	if not Base then return Text end

	--// Escape % in the text, it is inserted using format
	return Base:format((Text:gsub("%%", "%%%%")))
end

--// The "Window" Main.lua works with
function Ui:MakeWindowHandle(): table
	local Handle = {}

	function Handle:SetVisible(Visible: boolean)
		Flags:SetFlagValue("UiVisible", Visible)
	end
	function Handle:SetTitle(Title: string)
		Ui.Title = Title
	end
	--// Hides the UI, closes once the last message box was dismissed
	function Handle:Close()
		Ui.ClosePending = true
	end

	return Handle
end

function Ui:CreateMainWindow()
	self:StartImGui()

	local Window = self:MakeWindowHandle()
	self.Window = Window

	self:AuraCounterService()

	--// UiVisible flag callback (drawing also checks the flag every frame)
	Flags:SetFlagCallback("UiVisible", function(_, Visible)
		Window:SetVisible(Visible)
	end)

	return Window
end

--// Boiiii what did you say about Sigma Spy
function Ui:DisplayAura()
	local Rand = self.RandomSeed

	local AURA = Rand:NextInteger(1, 9999999)
	local AURADELAY = Rand:NextInteger(1, 5)

	local Title = `Sigma Spy | AURA: {AURA}`
	self.Title = self:TurnSeasonal(Title)

	task.wait(AURADELAY)
end

function Ui:AuraCounterService()
	task.spawn(function()
		while self.Started do
			self:DisplayAura()
		end
	end)
end

--// Modals ------------------------------------------------------------------
type AskConfig = {
	Title: string,
	Content: table,
	Options: table
}
function Ui:AskUser(Config: AskConfig): string
	local Modal = {
		Uid = NextUid(),
		Title = Config.Title,
		Text = table.concat(Config.Content, "\n"),
		Options = Config.Options,
	}
	table.insert(self.Modals, Modal)

	repeat task.wait() until Modal.Answer
	return Modal.Answer
end

function Ui:ShowModal(Lines: table)
	table.insert(self.Modals, {
		Uid = NextUid(),
		Title = "Sigma Spy",
		Text = table.concat(Lines, "\n"),
		Options = {"Okay"},
	})
end

function Ui:ShowUnsupportedExecutor(Name: string)
	Ui:ShowModal({
		"Unfortunately Sigma Spy is not supported on your executor",
		"The best free option is Swift (discord.gg/getswiftgg)",
		`\nYour executor: {Name}`
	})
end

function Ui:ShowUnsupported(FuncName: string)
	Ui:ShowModal({
		"Unfortunately Sigma Spy is not supported on your executor",
		`\nMissing function: {FuncName}`
	})
end

function Ui:DrawModals()
	local Modal = self.Modals[1]
	if not Modal then return end

	--// Invisible host window so modals work even while the main window is hidden
	local WindowFlags = Bor(
		G.ImGuiWindowFlags.NoTitleBar,
		G.ImGuiWindowFlags.NoResize,
		G.ImGuiWindowFlags.NoMove,
		G.ImGuiWindowFlags.NoScrollbar,
		G.ImGuiWindowFlags.NoBackground,
		G.ImGuiWindowFlags.NoSavedSettings,
		G.ImGuiWindowFlags.NoInputs
	)
	ImGui.SetNextWindowPos(ImVec2(0, 0))
	ImGui.SetNextWindowSize(ImVec2(1, 1))
	ImGui.Begin("##SigmaSpyModalHost", nil, WindowFlags)

	local PopupId = `{Modal.Title}##modal{Modal.Uid}`

	if not Modal.Opened then
		Modal.Opened = true
		ImGui.OpenPopup(PopupId)
	end

	local Visible = ImGui.BeginPopupModal(PopupId, nil, G.ImGuiWindowFlags.AlwaysAutoResize)
	if Visible then
		ImGui.PushTextWrapPos(420)
		ImGui.TextUnformatted(Modal.Text)
		ImGui.PopTextWrapPos()
		ImGui.Separator()

		for Index, Option in next, Modal.Options do
			if Index > 1 then ImGui.SameLine() end

			if ImGui.Button(`{Option}##opt{Index}`) then
				Modal.Answer = Option
				ImGui.CloseCurrentPopup()
			end
		end

		ImGui.EndPopup()
	end

	ImGui.End()

	--// Answered
	if Modal.Answer then
		table.remove(self.Modals, 1)
	end
end

--// Frame -------------------------------------------------------------------
function Ui:Frame()
	Backend.NewFrame()
	ImGui.NewFrame()

	self:DrawMainWindow()
	self:DrawWindows()
	self:DrawModals()

	ImGui.Render()
	Backend.RenderDrawData(ImGui.GetDrawData())

	--// Window:Close() was requested and every message has been read
	if self.ClosePending and #self.Modals == 0 then
		self:Shutdown()
	end
end

function Ui:GetWindowSize(): (number, number)
	local Device = self.IsMobileDevice and "Mobile" or "Desktop"
	local Size = self.Scales[Device]
	return Size[1], Size[2]
end

--// Touch devices have no keyboard to press P, so show a small button to reopen the UI
function Ui:DrawReopenButton()
	local WindowFlags = Bor(
		G.ImGuiWindowFlags.NoTitleBar,
		G.ImGuiWindowFlags.NoResize,
		G.ImGuiWindowFlags.NoScrollbar,
		G.ImGuiWindowFlags.NoSavedSettings,
		G.ImGuiWindowFlags.AlwaysAutoResize
	)
	ImGui.SetNextWindowPos(ImVec2(8, 8), G.ImGuiCond.FirstUseEver)
	ImGui.Begin("##SigmaSpyReopen", nil, WindowFlags)
	if ImGui.Button("Sigma Spy") then
		self:SetFlag("UiVisible", true)
	end
	ImGui.End()
end

function Ui:DrawMainWindow()
	if self.ClosePending then return end
	if not Flags:GetFlagValue("UiVisible") then
		if self.IsMobileDevice then self:DrawReopenButton() end
		return
	end

	local Width, Height = self:GetWindowSize()

	--// Never open larger than the screen (phones are ~700x350 in Roblox units)
	local Display = ImGui.GetIO().DisplaySize
	local Margin = self.IsMobileDevice and 8 or 40
	if Display and Display.x > 0 and Display.y > 0 then
		Width = math.min(Width, Display.x - Margin * 2)
		Height = math.min(Height, Display.y - Margin * 2)
	end

	--// Size picked in Options > Window size, applied once
	local Pending = self.PendingSize
	if Pending then
		self.PendingSize = nil
		local MaxW = Display and Display.x > 0 and Display.x - Margin or 4000
		local MaxH = Display and Display.y > 0 and Display.y - Margin or 4000
		Width = math.clamp(Pending[1], 280, MaxW)
		Height = math.clamp(Pending[2], 200, MaxH)
		self.CurrentSize = {Width, Height}
		ImGui.SetNextWindowSize(ImVec2(Width, Height), G.ImGuiCond.Always or 1)
	else
		ImGui.SetNextWindowSize(ImVec2(Width, Height), G.ImGuiCond.FirstUseEver)
	end
	ImGui.SetNextWindowPos(ImVec2(Margin, Margin), G.ImGuiCond.FirstUseEver)

	--// "###" keeps the window ID stable while the title changes
	local Open, Visible = ImGui.Begin(`{self.Title}###SigmaSpyMain`, true, 0)

	if Visible then
		if self.ContentReady then
			self:DrawContent()
		else
			ImGui.TextUnformatted("Loading...")
		end
	end
	ImGui.End()

	--// Close button = hide (press P to show again)
	if not Open then
		self:SetFlag("UiVisible", false)
	end
end

function Ui:CreateWindowContent(Window)
	self.CodeEditor = Editor.new(self.DefaultEditorContent)

	--// Stable order for the settings list
	local Order = {}
	for Name in next, Flags:GetFlags() do
		table.insert(Order, Name)
	end
	table.sort(Order, function(A, B)
		return Flags:GetFlag(A).Label < Flags:GetFlag(B).Label
	end)
	self.FlagOrder = Order

	self.EditorButtons = self:MakeEditorButtons()
	self.GlobalButtons = self:MakeGlobalButtons()
	self.ContentReady = true

	if Config.Debug then
		self.ConsoleLines = {"-- Created by depso"}
	end
end

--// Layout
function Ui:DrawContent()
	local Avail = ImGui.GetContentRegionAvail()
	local LeftWidth = math.clamp(Avail.x * 0.3, 140, 260)
	local Borders = G.ImGuiChildFlags.Borders

	--// Remotes list
	if ImGui.BeginChild("##Remotes", ImVec2(LeftWidth, 0), Borders) then
		self:DrawRemotesList()
	end
	ImGui.EndChild()

	ImGui.SameLine()

	--// Right side: information on top, editor below
	if ImGui.BeginChild("##Right", ImVec2(0, 0), 0) then
		local RightAvail = ImGui.GetContentRegionAvail()

		if ImGui.BeginChild("##Info", ImVec2(0, RightAvail.y * 0.4), Borders) then
			self:DrawInfoTabs()
		end
		ImGui.EndChild()

		self:DrawEditorPanel()
	end
	ImGui.EndChild()
end

--// Remotes list ----------------------------------------------------------------
function Ui:DrawLogEntry(Data: Log)
	local Selected = ActiveData == Data

	ImGui.PushStyleColor(G.ImGuiCol.Text, Data.TextColor)
	local Pressed = ImGui.Selectable(`{Data.ListText}###log{Data.Uid}`, Selected)
	ImGui.PopStyleColor()

	if Pressed then
		self:Defer(self.SetFocusedRemote, self, Data)
	end
end

function Ui:DrawRemotesList()
	local NoTreeNodes = Flags:GetFlagValue("NoTreeNodes")

	--// Flat list: every call is one line, virtualised with a clipper
	if NoTreeNodes then
		local Logs = self.FlatLogs
		local Count = #Logs

		local Clipper = G.ImGuiListClipper()
		Clipper:Begin(Count)
		while Clipper:Step() do
			for Index = Clipper.DisplayStart, Clipper.DisplayEnd - 1 do
				--// Newest first
				local Data = Logs[Count - Index]
				if Data then self:DrawLogEntry(Data) end
			end
		end
		Clipper:End()
		return
	end

	--// Grouped by remote
	local Groups = self.Groups
	for Index = #Groups, 1, -1 do
		local Header = Groups[Index]
		if Header.Removed then continue end

		local Entries = Header.Entries
		local Label = `{Header.Name} ({#Entries})###group{Header.Uid}`

		if ImGui.TreeNodeEx(Label, 0) then
			for EntryIndex = #Entries, 1, -1 do
				self:DrawLogEntry(Entries[EntryIndex])
			end
			ImGui.TreePop()
		end
	end
end

--// Information tabs ------------------------------------------------------------
function Ui:DrawInfoTabs()
	if not ImGui.BeginTabBar("##InfoTabs") then return end

	--// Focused remote
	if ActiveData then
		local TabFlags = 0
		if self.SelectRemoteTab then
			self.SelectRemoteTab = false
			TabFlags = G.ImGuiTabItemFlags.SetSelected
		end

		local Name = `Remote: {ActiveData.RemoteName}###RemoteTab`
		local Visible, Open = ImGui.BeginTabItem(Name, true, TabFlags)
		if Visible then
			self:DrawRemoteTab(ActiveData)
			ImGui.EndTabItem()
		end

		--// Tab closed with the X button
		if Open == false then
			ActiveData = nil
		end
	end

	if ImGui.BeginTabItem("Options###OptionsTab") then
		self:DrawOptionsTab()
		ImGui.EndTabItem()
	end

	if Config.Debug and ImGui.BeginTabItem("Console###ConsoleTab") then
		self:DrawConsoleTab()
		ImGui.EndTabItem()
	end

	ImGui.EndTabBar()
end

function Ui:DrawCheckboxes(Dict: table, Keys: table, Callback)
	for _, Key in next, Keys do
		local Pressed, Value = ImGui.Checkbox(Key, Dict[Key])
		if Pressed then
			Dict[Key] = Value
			--// Deferred: an error here must not break the ImGui frame (that closes the UI)
			if Callback then self:Defer(Callback, Key, Value) end
		end
	end
end

function Ui:DrawButtonRow(Buttons: table)
	for Index, Button in next, Buttons do
		if Index > 1 then ImGui.SameLine() end

		if ImGui.Button(`{Button.Text}##btn{Index}`) then
			self:Defer(Button.Callback)
		end
	end
end

function Ui:DrawRemoteTab(Data)
	local RemoteData = Data.RemoteData

	--// Remote options (Excluded / Blocked)
	ImGui.SeparatorText("Remote")
	self:DrawCheckboxes(RemoteData, Data.RemoteDataKeys, function()
		Process:UpdateRemoteData(Data.Id, RemoteData)
	end)

	--// Instance options
	self:DrawButtonRow(Data.RemoteButtons)

	--// Remote information table
	ImGui.SeparatorText("Information")
	local TableFlags = Bor(G.ImGuiTableFlags.Borders, G.ImGuiTableFlags.RowBg)
	if ImGui.BeginTable("##RemoteInfo", 2, TableFlags) then
		ImGui.TableSetupColumn("Name")
		ImGui.TableSetupColumn("Value")
		ImGui.TableHeadersRow()

		for _, Row in next, Data.InfoRows do
			ImGui.TableNextRow()
			ImGui.TableNextColumn()
			ImGui.TextUnformatted(Row[1])
			ImGui.TableNextColumn()
			ImGui.TextUnformatted(Row[2])
		end

		ImGui.EndTable()
	end
end

--// Window size controls (presets and +/- steppers), so the UI is never too big
function Ui:DrawWindowSizeOptions()
	local Size = self.CurrentSize
	if not Size then
		local Width, Height = self:GetWindowSize()
		Size = {Width, Height}
		self.CurrentSize = Size
	end

	ImGui.TextUnformatted(`Current: {math.floor(Size[1])} x {math.floor(Size[2])}`)

	local Presets = {
		{"Small", 360, 240},
		{"Medium", 480, 320},
		{"Large", 640, 400},
	}
	for Index, Preset in next, Presets do
		if Index > 1 then ImGui.SameLine() end
		if ImGui.Button(`{Preset[1]}##size{Index}`) then
			self.PendingSize = {Preset[2], Preset[3]}
		end
	end

	local Step = 40
	local Steppers = {
		{"Width -", -Step, 0}, {"Width +", Step, 0},
		{"Height -", 0, -Step}, {"Height +", 0, Step},
	}
	for Index, Stepper in next, Steppers do
		if Index % 2 == 0 then ImGui.SameLine() end
		if ImGui.Button(`{Stepper[1]}##step{Index}`) then
			self.PendingSize = {Size[1] + Stepper[2], Size[2] + Stepper[3]}
		end
	end
end

function Ui:DrawOptionsTab()
	ImGui.SeparatorText("Logs")
	self:DrawButtonRow(self.GlobalButtons)

	ImGui.SeparatorText("Settings")
	for _, Name in next, self.FlagOrder do
		local Flag = Flags:GetFlag(Name)

		local Pressed, Value = ImGui.Checkbox(`{Flag.Label}##flag{Name}`, Flag.Value)
		if Pressed then
			self:SetFlag(Name, Value)
		end

		--// Keybind hint
		local Keybind = Flag.Keybind
		if Keybind then
			ImGui.SameLine()
			ImGui.TextDisabled(`[{Keybind.Name}]`)
		end
	end

	ImGui.SeparatorText("Window size")
	self:DrawWindowSizeOptions()

	ImGui.SeparatorText("Information")
	ImGui.BulletText("Sigma spy - Written by depso!")
	ImGui.BulletText("Libraries: Roblox-Parser, ImGuiUI")
	ImGui.BulletText("Thank you syn.lua for suggesting I make this")
end

function Ui:DrawConsoleTab()
	self:DrawButtonRow({
		{
			Text = "Clear",
			Callback = function()
				table.clear(self.ConsoleLines)
			end
		},
		{
			Text = "Copy",
			Callback = function()
				self:SetClipboard(table.concat(self.ConsoleLines, "\n"))
			end
		},
		{
			Text = self.ConsoleEnabled and "Pause" or "Paused",
			Callback = function()
				self.ConsoleEnabled = not self.ConsoleEnabled
			end
		}
	})

	if ImGui.BeginChild("##ConsoleLines", ImVec2(0, 0), G.ImGuiChildFlags.Borders) then
		for _, Line in next, self.ConsoleLines do
			ImGui.TextUnformatted(Line)
		end

		--// Auto scroll
		if ImGui.GetScrollY() >= ImGui.GetScrollMaxY() - 2 then
			ImGui.SetScrollHereY(1)
		end
	end
	ImGui.EndChild()
end

function Ui:ConsoleLog(...: string?)
	if not self.ConsoleEnabled then return end
	if not Config.Debug then return end

	local Lines = self.ConsoleLines
	local Parts = table.pack(...)
	for Index = 1, Parts.n do
		Parts[Index] = tostring(Parts[Index])
	end

	table.insert(Lines, table.concat(Parts, " ", 1, Parts.n))
	if #Lines > 50 then
		table.remove(Lines, 1)
	end
end

--// Editor panel ------------------------------------------------------------------
function Ui:MakeActiveDataCallback(Name: string)
	return function(...)
		if not ActiveData then return end
		return ActiveData[Name](ActiveData, ...)
	end
end

function Ui:DrawMenuButton(Label: string, Menu: table?)
	local PopupId = `##menu{Label}`

	if ImGui.Button(Label) then
		ImGui.OpenPopup(PopupId)
	end

	if ImGui.BeginPopup(PopupId) then
		if not Menu then
			ImGui.TextDisabled("Select a remote first")
		else
			for _, Item in next, Menu do
				if ImGui.Selectable(Item[1]) then
					self:Defer(Item[2])
				end
			end
		end
		ImGui.EndPopup()
	end
end

function Ui:DrawEditorPanel()
	local CodeEditor = self.CodeEditor
	local FooterHeight = ImGui.GetFrameHeightWithSpacing()

	CodeEditor:Draw("##MainEditor", ImVec2(-1, -FooterHeight))

	--// Buttons
	local Buttons = self.EditorButtons
	for Index, Button in next, Buttons do
		if Index > 1 then ImGui.SameLine() end

		if ImGui.Button(`{Button.Text}##ed{Index}`) then
			self:Defer(Button.Callback)
		end
	end

	ImGui.SameLine()
	self:DrawMenuButton("Script", ActiveData and ActiveData.ScriptMenu)
	ImGui.SameLine()
	self:DrawMenuButton("Build", ActiveData and ActiveData.BuildMenu)
	ImGui.SameLine()

	if ImGui.Button("Pop-out") then
		self:Defer(function()
			local Script = CodeEditor:GetText()
			local Tile = ActiveData and ActiveData.Task or "Sigma Spy"
			self:MakeEditorPopoutWindow(Script, {
				Title = Tile
			})
		end)
	end
end

function Ui:MakeEditorButtons()
	return {
		{
			Text = "Copy",
			Callback = function()
				self:SetClipboard(self.CodeEditor:GetText())
			end
		},
		{
			Text = "Run",
			Callback = function()
				local Script = self.CodeEditor:GetText()
				local Func, Error = loadstring(Script, "SigmaSpy-USERSCRIPT")

				--// Syntax check
				if not Func then
					self:ShowModal({"Error running script!\n", Error})
					return
				end

				Func()
			end
		},
		{
			Text = "Get return",
			Callback = self:MakeActiveDataCallback("GetReturn")
		},
	}
end

function Ui:MakeGlobalButtons()
	return {
		{
			Text = "Clear logs",
			Callback = function()
				ActiveData = nil
				self:ClearLogs()
			end,
		},
		{
			Text = "Clear blocks",
			Callback = function()
				Process:UpdateAllRemoteData("Blocked", false)
			end,
		},
		{
			Text = "Clear excludes",
			Callback = function()
				Process:UpdateAllRemoteData("Excluded", false)
			end,
		},
		{
			Text = "Join Discord",
			Callback = function()
				Process:PromptDiscordInvite("s9ngmUDWgb")
				self:SetClipboard("https://discord.gg/s9ngmUDWgb")
			end,
		},
		{
			Text = "Copy Github",
			Callback = function()
				self:SetClipboard("https://github.com/depthso/Sigma-Spy")
			end,
		},
		{
			Text = "Edit Spoofs",
			Callback = function()
				self:EditFile("Return spoofs.lua", true, function(Window, Content: string)
					Window:Close()
					CommChannel:Fire("UpdateSpoofs", Content)
				end)
			end,
		}
	}
end

--// Extra windows (pop-out editors, connection viewer) ----------------------------
local WindowClass = {}
WindowClass.__index = WindowClass

function WindowClass:Close()
	self.Open = false
end

function Ui:NewWindow(Config: table): table
	local Window = setmetatable({
		Uid = NextUid(),
		Open = true,
		Title = Config.Title or "Sigma Spy",
		Size = Config.Size or {560, 360},
		Draw = Config.Draw,
	}, WindowClass)

	table.insert(self.Windows, Window)
	return Window
end

function Ui:DrawWindows()
	local Windows = self.Windows

	for Index = #Windows, 1, -1 do
		local Window = Windows[Index]

		if Window.Open then
			ImGui.SetNextWindowSize(ImVec2(Window.Size[1], Window.Size[2]), G.ImGuiCond.FirstUseEver)
			ImGui.SetNextWindowPos(ImVec2(80 + (Index * 20), 80 + (Index * 20)), G.ImGuiCond.FirstUseEver)

			local Open, Visible = ImGui.Begin(`{Window.Title}###window{Window.Uid}`, true, 0)
			if Visible then
				Window:Draw()
			end
			ImGui.End()

			if not Open then Window.Open = false end
		end

		if not Window.Open then
			table.remove(Windows, Index)
		end
	end
end

function Ui:MakeEditorPopoutWindow(Content: string, WindowConfig: table)
	WindowConfig = WindowConfig or {}

	local CodeEditor = Editor.new(Content or "")
	local Buttons = WindowConfig.Buttons or {}

	--// Default buttons
	table.insert(Buttons, {
		Text = "Copy",
		Callback = function()
			self:SetClipboard(CodeEditor:GetText())
		end
	})

	local Window = self:NewWindow({
		Title = WindowConfig.Title,
		Size = WindowConfig.Size,
		Draw = function()
			local FooterHeight = ImGui.GetFrameHeightWithSpacing()
			CodeEditor:Draw("##PopoutEditor", ImVec2(-1, -FooterHeight))
			self:DrawButtonRow(Buttons)
		end
	})

	return CodeEditor, Window
end

function Ui:EditFile(FilePath: string, InFolder: boolean, OnSaveFunc: ((table, string) -> nil)?)
	local Folder = Files.FolderName
	local CodeEditor, Window

	--// Relative to Sigma Spy folder
	if InFolder then
		FilePath = `{Folder}/{FilePath}`
	end

	--// Get file content
	local Content = readfile(FilePath)
	Content = Content:gsub("\r\n", "\n")

	local Buttons = {
		{
			Text = "Save",
			Callback = function()
				local Script = CodeEditor:GetText()
				local Success, Error = loadstring(Script, "SigmaSpy-Editor")

				--// Syntax check
				if not Success then
					self:ShowModal({"Error saving file!\n", Error})
					return
				end

				--// Save contents
				writefile(FilePath, Script)

				--// Invoke on save function
				if OnSaveFunc then
					OnSaveFunc(Window, Script)
				end
			end
		}
	}

	--// Create Editor Window
	CodeEditor, Window = self:MakeEditorPopoutWindow(Content, {
		Title = `Editing: {FilePath}`,
		Buttons = Buttons
	})
end

function Ui:Decompile(Editor: table, Script: Script)
	local Header = "--BOOIIII THIS IS SO TUFF FLIPPY SKIBIDI AURA (SIGMA SPY)"
	Editor:SetText("--Decompiling... +9999999 AURA (mango phonk)")

	--// Decompile script
	local Decompiled, IsError = Process:Decompile(Script)

	--// Add header for successful decompilations
	if not IsError then
		Decompiled = `{Header}\n{Decompiled}`
	end

	Editor:SetText(Decompiled)
end

--// Connections viewer ------------------------------------------------------------
function Ui:ViewConnections(RemoteName: string, Signal: RBXScriptSignal)
	local ToDisplay = {"Enabled", "LuaConnection", "Script"}

	--// Get filtered connections
	local Connections = Process:FilterConnections(Signal, ToDisplay)

	self:NewWindow({
		Title = `Connections for: {RemoteName}`,
		Size = {520, 280},
		Draw = function()
			local TableFlags = Bor(G.ImGuiTableFlags.Borders, G.ImGuiTableFlags.RowBg)
			if not ImGui.BeginTable("##Connections", 3, TableFlags) then return end

			for _, Name in next, ToDisplay do
				ImGui.TableSetupColumn(Name)
			end
			ImGui.TableHeadersRow()

			for Index, Row in next, Connections do
				ImGui.TableNextRow()

				--// Enabled
				ImGui.TableNextColumn()
				local Label = Row.Enabled and "Disable" or "Enable"
				if ImGui.Button(`{Label}##enabled{Index}`) then
					self:Defer(function()
						Row.Enabled = not Row.Enabled

						if Row.Enabled then
							Row.Connection:Enable()
						else
							Row.Connection:Disable()
						end
					end)
				end

				--// LuaConnection
				ImGui.TableNextColumn()
				ImGui.TextUnformatted(tostring(Row.LuaConnection))

				--// Script
				ImGui.TableNextColumn()
				ImGui.TextUnformatted(self:FilterName(tostring(Row.Script), 60))
				ImGui.SameLine()

				if ImGui.Button(`Decompile##script{Index}`) then
					self:Defer(function()
						local Script = Row.Script
						local Task = self:FilterName(`Viewing: {Script}.lua`, 200)
						local Editor = self:MakeEditorPopoutWindow(nil, {
							Title = Task
						})
						self:Decompile(Editor, Script)
					end)
				end
			end

			ImGui.EndTable()
		end
	})
end

--// Focused remote ----------------------------------------------------------------
function Ui:SetFocusedRemote(Data)
	--// Unpack remote data
	local Remote = Data.Remote
	local Method = Data.Method
	local IsReceive = Data.IsReceive
	local Script = Data.CallingScript
	local ClassData = Data.ClassData
	local HeaderData = Data.HeaderData
	local ValueSwaps = Data.ValueSwaps
	local Args = Data.Args
	local Id = Data.Id

	--// Flags
	local TableArgs = Flags:GetFlagValue("TableArgs")
	local NoVariables = Flags:GetFlagValue("NoVariables")

	--// Unpack info
	local RemoteData = Process:GetRemoteData(Id)
	local IsRemoteFunction = ClassData.IsRemoteFunction
	local RemoteName = self:FilterName(`{Remote}`, 50)

	--// UI data
	local CodeEditor = self.CodeEditor
	local ToDisplay = self.DisplayRemoteInfo

	--// Create new parser
	local Module = Generation:NewParser({
		NoVariables = NoVariables
	})
	local Parser = Module.Parser
	local Formatter = Module.Formatter
	Formatter:SetValueSwaps(ValueSwaps)

	--// Set this log to be selected
	ActiveData = Data
	Data.RemoteName = RemoteName
	Data.RemoteData = RemoteData
	self.SelectRemoteTab = true

	--// Remote option checkboxes
	local Keys = {}
	for Key in next, RemoteData do
		table.insert(Keys, Key)
	end
	table.sort(Keys)
	Data.RemoteDataKeys = Keys

	--// Information rows (computed once, not every frame)
	local InfoRows = {}
	for _, Name in next, ToDisplay do
		local Value = Data[Name]
		if Value == nil then continue end

		table.insert(InfoRows, {Name, self:FilterName(`{Value}`, 150)})
	end
	Data.InfoRows = InfoRows

	local function SetIDEText(Content: string, Task: string?)
		Data.Task = Task or "Sigma Spy"
		CodeEditor:SetText(Content)
	end
	local function DataConnection(Name, ...)
		local Args = {...}
		return function()
			return Data[Name](Data, Process:Unpack(Args))
		end
	end
	local function ScriptCheck(Script, NoMissingCheck: boolean): boolean?
		--// Reject client events
		if IsReceive then
			Ui:ShowModal({
				"Recieves do not have a script because it's a Connection"
			})
			return
		end

		--// Check if script exists
		if not Script and not NoMissingCheck then
			Ui:ShowModal({"The Script has been destroyed by the game (-9999999 AURA)"})
			return
		end

		return true
	end

	--// Functions
	function Data:SaveScript()
		local FilePath = Generation:TimeStampFile(self.Task)
		writefile(FilePath, CodeEditor:GetText())

		Ui:ShowModal({"Saved script to", FilePath})
	end
	function Data:SaveBytecode()
		--// Problem check
		if not ScriptCheck(Script, true) then return end

		--// getscriptbytecode
		local Success, Bytecode = pcall(getscriptbytecode, Script)
		if not Success then
			Ui:ShowModal({"Failed to get Scripte bytecode (-9999999 AURA)"})
			return
		end

		--// Save file
		local PathBase = `{Script} %s.txt`
		local FilePath = Generation:TimeStampFile(PathBase)
		writefile(FilePath, Bytecode)

		Ui:ShowModal({"Saved bytecode to", FilePath})
	end
	function Data:MakeScript(ScriptType: string)
		local Script = Generation:RemoteScript(Module, self, ScriptType)
		SetIDEText(Script, `Editing: {RemoteName}.lua`)
	end
	function Data:RepeatCall()
		local Signal = Hook:Index(Remote, Method)

		if IsReceive then
			firesignal(Signal, Process:Unpack(Args))
		else
			Signal(Remote, Process:Unpack(Args))
		end
	end
	function Data:GetReturn()
		local ReturnValues = self.ReturnValues

		--// Error messages
		if not IsRemoteFunction then
			Ui:ShowModal({"The Remote is not a Remote Function (-9999999 AURA)"})
			return
		end
		if not ReturnValues then
			Ui:ShowModal({"No return values (-9999999 AURA)"})
			return
		end

		--// Generate script
		local Script = Generation:TableScript(Module, ReturnValues)
		SetIDEText(Script, `Return Values for: {RemoteName}`)
	end
	function Data:GenerateInfo()
		--// Problem check
		if not ScriptCheck(nil, true) then return end

		--// Generate script
		local Script = Generation:AdvancedInfo(Module, self)
		SetIDEText(Script, `Advanced Info for: {RemoteName}`)
	end
	function Data:Decompile(WhichScript: string)
		local DecompilePopout = Flags:GetFlagValue("DecompilePopout")
		local ToDecompile = Data[WhichScript]
		local Editor = CodeEditor

		--// Problem check
		if not ScriptCheck(ToDecompile, true) then return end
		local Task = Ui:FilterName(`Viewing: {ToDecompile}.lua`, 200)

		--// Automatically Pop-out the editor for decompiling if enabled
		if DecompilePopout then
			Editor = Ui:MakeEditorPopoutWindow("", {
				Title = Task
			})
		end

		Ui:Decompile(Editor, ToDecompile)
	end

	--// Popup menus of the editor panel (ordered)
	Data.ScriptMenu = {
		{"Caller Info", DataConnection("GenerateInfo")},
		{"Decompile", DataConnection("Decompile", "SourceScript")},
		{"Decompile Calling", DataConnection("Decompile", "CallingScript")},
		{"Repeat Call", DataConnection("RepeatCall")},
		{"Save Bytecode", DataConnection("SaveBytecode")},
	}
	Data.BuildMenu = {
		{"Save", DataConnection("SaveScript")},
		{"Call Remote", DataConnection("MakeScript", "Remote")},
		{"Block Remote", DataConnection("MakeScript", "Block")},
		{"Repeat For", DataConnection("MakeScript", "Repeat")},
		{"Spam Remote", DataConnection("MakeScript", "Spam")},
	}

	--// Instance options
	Data.RemoteButtons = {
		{
			Text = "Copy script path",
			Callback = function()
				if not Script then
					Ui:ShowModal({"The Script has been destroyed by the game (-9999999 AURA)"})
					return
				end

				self:SetClipboard((Parser:MakePathString({
					Object = Script,
					NoVariables = true
				})))
			end,
		},
		{
			Text = "Copy remote path",
			Callback = function()
				self:SetClipboard((Parser:MakePathString({
					Object = Remote,
					NoVariables = true
				})))
			end,
		},
		{
			Text = "Remove log",
			Callback = function()
				HeaderData:Remove()
				ActiveData = nil
			end,
		},
		{
			Text = "Dump logs",
			Callback = function()
				local Logs = HeaderData.Entries
				local FilePath = Generation:DumpLogs(Logs)
				self:ShowModal({"Saved dump to", FilePath})
			end,
		},
		{
			Text = "View Connections",
			Callback = function()
				local ReceiveMethod = ClassData.Receive[1]
				local Signal = Remote[ReceiveMethod]
				self:ViewConnections(RemoteName, Signal)
			end,
		}
	}

	--// Arguments table script
	if TableArgs then
		local Parsed = Generation:TableScript(Module, Args)
		SetIDEText(Parsed, `Arguments for {RemoteName}`)
		return
	end

	--// Remote call script
	Data:MakeScript("Remote")
end

--// Log storage ------------------------------------------------------------------
function Ui:GetRemoteHeader(Data: Log)
	local LogLimit = self.LogLimit
	local Logs = self.Logs

	--// Remote info
	local Id = Data.Id
	local Remote = Data.Remote
	local RemoteName = self:FilterName(`{Remote}`, 30)

	--// Check for existing group
	local Existing = Logs[Id]
	if Existing then return Existing end

	--// Header data
	local HeaderData = {
		Uid = NextUid(),
		Name = RemoteName,
		LogCount = 0,
		Data = Data,
		Entries = {}
	}

	function HeaderData:CheckLimit()
		local Entries = self.Entries
		if #Entries < LogLimit then return end

		--// Remove the oldest entry
		local Log = table.remove(Entries, 1)
		Log.Removed = true
		Ui.FlatDirty = true
	end

	function HeaderData:LogAdded(Data)
		--// Increment log count
		self.LogCount += 1
		self:CheckLimit()

		--// Add entry
		table.insert(self.Entries, Data)

		return self
	end

	function HeaderData:Remove()
		self.Removed = true

		for _, Log in next, self.Entries do
			Log.Removed = true
		end
		table.clear(self.Entries)

		Logs[Id] = nil
		Ui.FlatDirty = true
		Ui.GroupsDirty = true
	end

	table.insert(self.Groups, HeaderData)
	Logs[Id] = HeaderData
	return HeaderData
end

function Ui:ClearLogs()
	--// Replace tables instead of clearing, the frame may still be iterating them
	self.Logs = {}
	self.Groups = {}
	self.FlatLogs = {}
end

--// Drop removed entries (runs from the log service, never mid-frame)
function Ui:CompactLogs()
	if self.FlatDirty then
		self.FlatDirty = false

		local New = {}
		for _, Log in next, self.FlatLogs do
			if not Log.Removed then table.insert(New, Log) end
		end
		self.FlatLogs = New
	end

	if self.GroupsDirty then
		self.GroupsDirty = false

		local New = {}
		for _, Header in next, self.Groups do
			if not Header.Removed then table.insert(New, Header) end
		end
		self.Groups = New
	end
end

function Ui:QueueLog(Data)
	local LogQueue = self.LogQueue
	Process:Merge(Data, {
		Args = Process:DeepCloneTable(Data.Args),
	})

	if Data.ReturnValues then
		Data.ReturnValues = Process:DeepCloneTable(Data.ReturnValues)
	end

	table.insert(LogQueue, Data)
end

function Ui:ProcessLogQueue()
	local Queue = self.LogQueue

	--// Pop from the front. (Removing while iterating with next skips entries)
	local Processed = 0
	while #Queue > 0 and Processed < 25 do
		local Data = table.remove(Queue, 1)
		Processed += 1

		local Success, Error = pcall(self.CreateLog, self, Data)
		if not Success then
			warn("[Sigma Spy] Failed to create log:", Error)
		end
	end
end

function Ui:BeginLogService()
	task.spawn(function()
		local LastCompact = 0

		while true do
			self:ProcessLogQueue()

			if os.clock() - LastCompact > 0.25 then
				LastCompact = os.clock()
				self:CompactLogs()
			end

			task.wait()
		end
	end)
end

function Ui:FilterName(Name: string, CharacterLimit: number?): string
	local Trimmed = Name:sub(1, CharacterLimit or 20)
	local Filtred = Trimmed:gsub("[\n\r]", "")
	Filtred = Generation:MakePrintable(Filtred)

	return Filtred
end

function Ui:CreateLog(Data: Log)
	--// Unpack log data
	local Remote = Data.Remote
	local Method = Data.Method
	local Args = Data.Args
	local IsReceive = Data.IsReceive
	local Id = Data.Id
	local Timestamp = Data.Timestamp
	local IsExploit = Data.IsExploit

	local IsNilParent = Hook:Index(Remote, "Parent") == nil
	local RemoteData = Process:GetRemoteData(Id)

	--// Paused
	local Paused = Flags:GetFlagValue("Paused")
	if Paused then return end

	--// Check caller (Ignore exploit calls)
	local LogExploit = Flags:GetFlagValue("LogExploit")
	if not LogExploit and IsExploit then return end

	--// IgnoreNil
	local IgnoreNil = Flags:GetFlagValue("IgnoreNil")
	if IgnoreNil and IsNilParent then return end

	--// LogRecives check
	local LogRecives = Flags:GetFlagValue("LogRecives")
	if not LogRecives and IsReceive then return end

	local SelectNewest = Flags:GetFlagValue("SelectNewest")
	local NoTreeNodes = Flags:GetFlagValue("NoTreeNodes")

	--// Excluded check
	if RemoteData.Excluded then return end

	--// Deserialize arguments
	Args = Communication:DeserializeTable(Args)

	--// Deep clone data
	local ClonedArgs = Process:DeepCloneTable(Args)
	Data.Args = ClonedArgs
	Data.ValueSwaps = Generation:MakeValueSwapsTable(Timestamp)

	--// Generate log title
	local Color = Config.MethodColors[Method:lower()] or Color3.new(1, 1, 1)
	local Text = NoTreeNodes and `{Remote} | {Method}` or Method

	--// FindStringForName check
	local FindString = Flags:GetFlagValue("FindStringForName")
	if FindString then
		for _, Arg in next, ClonedArgs do
			if typeof(Arg) == "string" then
				local Filtred = self:FilterName(Arg)
				Text = `{Filtred} | {Text}`
				break
			end
		end
	end

	--// Fetch HeaderData by the RemoteID used for stacking
	local Header = self:GetRemoteHeader(Data)

	--// Display data
	Data.Uid = NextUid()
	Data.HeaderData = Header
	Data.ListText = self:FilterName(Text, 200)
	Data.TextColor = ImVec4(Color.R, Color.G, Color.B, 1)

	Header:LogAdded(Data)
	table.insert(self.FlatLogs, Data)

	--// Auto select check
	local GroupSelected = ActiveData and ActiveData.HeaderData == Header
	if SelectNewest and GroupSelected then
		self:SetFocusedRemote(Data)
	end
end

return Ui
