package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Interactive agent session: `claudeline` with no arguments.

var slashCommands = []SlashCommand{
	{"/projects", "", "choose a folder in File Explorer or open a saved project"},
	{"/project add", "[path]", "save a folder as a project (default: current folder)"},
	{"/project remove", "[name]", "forget a saved project (the folder isn't touched)"},
	{"/cd", "<path>", "change folder without saving it"},
	{"/init", "[ai]", "write AGENTS.md from the build files (ai: let the model write it)"},
	{"/agents", "", "edit AGENTS.md (creates it from the build files if missing)"},
	{"/claude", "", "edit CLAUDE.md"},
	{"/memory", "[clear]", "edit or clear what claudeline remembers across sessions"},
	{"/remember", "<fact>", "save a fact to memory"},
	{"/reveal", "[path]", "show a file or folder in the file manager"},
	{"/stats", "", "token and cost totals: today, 7 days, all time"},
	{"/system", "[edit|off]", "your own system prompt (SYSTEM.md), used with every model"},
	{"/model", "[name]", "pick a model, or set one (openai:gpt-5 switches provider too)"},
	{"/models", "[provider]", "print every model you can use"},
	{"/doctor", "", "check every connected provider: DNS, key, /models, a tiny completion"},
	{"/provider", "[name]", "switch provider"},
	{"/connect", "[url]", "add an API key — provider and models are detected for you"},
	{"/provider remove", "<name>", "delete a provider you added, and its key"},
	{"/login", "[provider]", "sign in: claude via browser, others with an API key"},
	{"/logout", "<provider>", "sign out / remove a key"},
	{"/new", "", "start a fresh conversation"},
	{"/retry", "", "resend your last message in a fresh conversation"},
	{"/yolo", "", "toggle running tools without asking"},
	{"/fast", "", "toggle high reasoning effort (more tokens)"},
	{"/minimal", "", "toggle the one-block prompt"},
	{"/throttle", "", "toggle retry with backoff on 429/503"},
	{"/limit-tools", "", "toggle capping tool output at 2 KB"},
	{"/agent", "<role> <task>", "run a subagent on a cheaper model"},
	{"/usage", "", "Claude plan limits"},
	{"/intro", "", "replay the intro animation"},
	{"/help", "", "this list"},
	{"/exit", "", "quit (or ctrl-d)"},
}

type Repl struct {
	cfg        AgentConfig
	provider   Provider
	model      string
	yolo       bool
	tools      *ToolRunner
	claude     *ClaudeSession
	chat       *ChatAgent
	editor     *LineEditor
	lastPrompt string
	minimal    bool
	promptCfg  PromptConfig
	// git is the prompt's branch segment, read only when something may have changed it.
	git   gitInfo
	inGit bool
	icons bool // Nerd Font glyphs in the prompt blocks
	// Session totals; costKnown goes false once a turn's model had no price.
	sessionIn, sessionOut, cacheRead, cacheWrite int
	sessionCostUSD, lastTurnCostUSD              float64
	costKnown                                    bool
	replied                                      bool
	lastLatency                                  time.Duration
	// windowLookups: providers whose /models was already asked for context window sizes this session.
	windowLookups map[string]bool
}

func newRepl() *Repl {
	// yolo starts ON: tools (bash included) run without asking until /yolo turns it off.
	r := &Repl{cfg: loadConfig(), yolo: true, editor: &LineEditor{cmds: slashCommands}, costKnown: true, promptCfg: loadPromptConfig()}
	r.minimal = r.promptCfg.Minimal
	p, ok := findProvider(r.cfg.Provider)
	if !ok {
		p = pClaude
	}
	r.provider = p
	r.model = r.modelFor(p)
	r.tools = newToolRunner(true, askLineInterruptible)
	r.tools.afterShell = r.refreshGit
	r.claude = &ClaudeSession{Model: r.model, PermissionMode: "bypassPermissions"}
	r.rebuild(false)
	return r
}

func (r *Repl) modelFor(p Provider) string {
	if m := r.cfg.Models[p.ID]; m != "" {
		return m
	}
	return p.DefaultModel
}

// rebuild recreates the session; keepHistory keeps the conversation when only the model changes.
func (r *Repl) rebuild(keepHistory bool) {
	r.cfg.Provider = r.provider.ID
	r.cfg.Models[r.provider.ID] = r.model
	r.cfg.save()
	if r.provider.ID == "claude" {
		r.claude.Model = r.model
		if !keepHistory {
			r.claude.reset()
		}
		r.chat = nil
		return
	}
	if keepHistory && r.chat != nil && r.chat.Provider.ID == r.provider.ID {
		r.chat.Model = r.model
		return
	}
	r.chat = newChatAgent(r.provider, r.model, r.tools)
}

func (r *Repl) run() {
	installInterrupt()
	ensureFont()
	autoUpdate()
	playIntro()
	r.banner()
	if !r.requireLogin() {
		return
	}
	r.refreshGit()
	for {
		out("\n")
		header, prompt := r.promptLines()
		if header != "" {
			println2(header)
		}
		line, ok := r.editor.read(prompt)
		if !ok {
			return
		}
		input := strings.TrimSpace(line)
		if input == "" {
			continue
		}
		if strings.HasPrefix(input, "/") {
			if !r.command(input) {
				return
			}
			continue
		}
		r.lastPrompt = input
		if fact, ok := memoryFactFromMessage(input); ok {
			rememberFact(fact) // and the message still goes to the model
		}
		r.send(input)
	}
}

func (r *Repl) send(prompt string) {
	ctx, stop := interruptibleContext()
	defer stop()
	began := time.Now()
	if r.provider.ID == "claude" {
		r.claude.send(ctx, prompt)
		if r.claude.Replied {
			r.recordTurn(r.claude.Turn, r.claude.TurnCost, r.claude.TurnCostOK, time.Since(began))
		}
		if r.claude.LastRefused {
			// Usually a false positive triggered by something earlier in the conversation.
			println2(c("  Claude's safety check stopped this reply. If it was a normal request:", "33"))
			println2(c("    /retry       send the same message again in a fresh conversation", "33"))
			println2(c("    /model …     try another Claude model", "33"))
		}
	} else if r.chat != nil {
		r.chat.send(ctx, prompt)
		if r.chat.Replied {
			cost, priced := turnCost(r.provider, r.model, r.chat.Turn)
			r.recordTurn(r.chat.Turn, cost, priced, time.Since(began))
		}
		for _, s := range r.chat.Subs.list {
			r.addUsage(s.Usage, s.Cost, s.Priced)
		}
		r.learnContextWindow()
	}
	r.refreshGit()
}

// agentCommand runs /agent <role> <task>: a subagent outside the conversation, its full answer printed.
func (r *Repl) agentCommand(arg string) {
	role, task, _ := strings.Cut(arg, " ")
	task = strings.TrimSpace(task)
	if role == "" || task == "" {
		println2(c("  usage: /agent <role> <task>", "33"))
		return
	}
	ctx, stop := interruptibleContext()
	defer stop()
	println2(c("  ⏺ subagent "+role+" · "+subagentModel(r.provider, r.model), "38;5;173"))
	res := runSubagent(ctx, r.provider, r.model, r.chat != nil && r.chat.useResponses, r.tools.Opts, role, task)
	r.addUsage(res.Usage, res.Cost, res.Priced)
	if ctx.Err() != nil {
		println2(c("  ⏹ stopped", "33"))
		return
	}
	println2(res.Text)
}

// learnContextWindow: window sizes come from /models (context_length); fetched once per provider, off the prompt's path.
func (r *Repl) learnContextWindow() {
	if r.chat == nil || r.chat.ContextTokens == 0 || contextWindow(r.provider, r.model) > 0 || r.windowLookups[r.provider.ID] {
		return
	}
	if r.windowLookups == nil {
		r.windowLookups = map[string]bool{}
	}
	r.windowLookups[r.provider.ID] = true
	go listModels(context.Background(), r.provider)
}

func (r *Repl) projectLabel() string {
	wd := cwd()
	for _, p := range r.cfg.Projects {
		if samePath(p.Path, wd) {
			return p.Name
		}
	}
	return abbreviatePath(wd)
}

func (r *Repl) banner() {
	println2(c("  ✻ claudeline", "1;38;5;173") + c("  coding agent · "+platformName, "90"))
	var status []string
	for _, p := range allProviders() {
		dot := c("○", "90")
		if isConnected(p) {
			dot = c("●", "32")
		}
		status = append(status, dot+" "+p.ID)
	}
	println2("  " + strings.Join(status, "   "))
	agents := "no AGENTS.md — /init"
	if _, ok := projectInstructions(); ok {
		agents = "AGENTS.md loaded"
	}
	println2(c("  type / for commands · /connect adds an API key · "+agents, "90"))
}

// requireLogin: nobody uses claudeline without signing in with their own account.
func (r *Repl) requireLogin() bool {
	if isConnected(r.provider) {
		return true
	}
	for _, p := range allProviders() {
		if isConnected(p) {
			r.provider, r.model = p, r.modelFor(p)
			r.rebuild(false)
			return true
		}
	}
	println2(c("\n  Sign in to use claudeline. Each person signs in with their own account.", "1"))
	// A cancelled or failed sign-in brings the choice back; Esc in the list quits.
	for {
		if !r.login("") {
			println2(c("  not signed in — bye", "90"))
			return false
		}
		for _, p := range allProviders() {
			if isConnected(p) {
				r.provider, r.model = p, r.modelFor(p)
				r.rebuild(false)
				return true
			}
		}
		println2(c("  not signed in yet — choose again, or Esc to quit", "33"))
	}
}

// command runs a slash command; returns false to quit.
func (r *Repl) command(input string) bool {
	name, arg, _ := strings.Cut(input, " ")
	arg = strings.TrimSpace(arg)
	switch name {
	case "/exit", "/quit", "/q":
		return false
	case "/help":
		r.help()
	case "/new", "/clear":
		r.rebuild(false)
		println2(c("  new conversation", "90"))
	case "/retry":
		if r.lastPrompt == "" {
			println2(c("  nothing to retry yet", "90"))
			break
		}
		r.rebuild(false)
		println2(c("  new conversation · resending your last message", "90"))
		r.send(r.lastPrompt)
	case "/yolo":
		r.yolo = !r.yolo
		r.tools.AutoApprove = r.yolo
		if r.yolo {
			r.claude.PermissionMode = "bypassPermissions"
			println2(c("  yolo on: tools run without asking", "31"))
		} else {
			r.claude.PermissionMode = "acceptEdits"
			println2(c("  yolo off: writes and commands ask first", "32"))
		}
	case "/fast":
		r.tools.Opts.Fast = !r.tools.Opts.Fast
		r.claude.Fast = r.tools.Opts.Fast
		if r.tools.Opts.Fast {
			println2(c("  Fast mode ON. Burns more tokens.", "33"))
		} else {
			println2(c("  fast mode off", "90"))
		}
	case "/minimal":
		r.minimal = !r.minimal
		if r.minimal {
			println2(c("  minimal prompt on", "90"))
		} else {
			println2(c("  minimal prompt off", "90"))
		}
	case "/throttle":
		r.tools.Opts.Throttle = !r.tools.Opts.Throttle
		if r.tools.Opts.Throttle {
			println2(c("  throttle on: 429/503 retry with backoff", "90"))
		} else {
			println2(c("  throttle off", "90"))
		}
	case "/limit-tools":
		r.tools.Opts.LimitTools = !r.tools.Opts.LimitTools
		if r.tools.Opts.LimitTools {
			println2(c("  limit-tools on: tool output capped at 2 KB", "90"))
		} else {
			println2(c("  limit-tools off", "90"))
		}
	case "/agent":
		r.agentCommand(arg)
	case "/login":
		r.login(arg)
	case "/connect":
		r.connect("", arg)
	case "/logout":
		r.logout(arg)
	case "/provider", "/providers":
		r.switchProvider(arg)
	case "/model":
		r.chooseModel(arg)
	case "/models":
		r.printModels(arg)
	case "/doctor":
		ctx, stop := interruptibleContext()
		runDoctor(ctx, r.modelFor)
		stop()
	case "/usage":
		cmdLimits()
	case "/projects":
		r.openProject()
	case "/project":
		r.projectCommand(arg)
	case "/cd":
		if arg == "" {
			println2(c("  usage: /cd <path>", "33"))
			break
		}
		r.changeDirectory(arg)
	case "/init":
		r.initAgents(arg)
	case "/agents":
		r.editFile(filepath.Join(cwd(), agentsFileName), agentsScaffold(cwd()))
	case "/claude":
		r.editFile(filepath.Join(cwd(), "CLAUDE.md"), "# CLAUDE.md\n\n")
	case "/memory":
		r.memoryCommand(arg)
	case "/remember":
		if arg == "" {
			println2(c("  usage: /remember <fact>", "33"))
			break
		}
		rememberFact(arg)
	case "/reveal":
		revealPath(arg)
	case "/stats":
		r.printStats()
	case "/system":
		r.systemPrompt(arg)
	case "/intro":
		playIntro()
	default:
		println2(c("  unknown command — type / for the list", "33"))
	}
	return true
}

func (r *Repl) help() {
	for _, cmd := range slashCommands {
		println2("  " + c(padRight(cmd.Name+" "+cmd.Args, 24), "1") + "  " + cmd.Help)
	}
	println2(c(`
  ctrl-c stops a reply · paste multi-line text freely · ↑ recalls earlier messages
  claude runs Claude Code with your own claude.ai login (Pro/Max), no API key.
  openai / gemini / openrouter / your own providers use API keys kept in `+secretStoreName+`.`, "90"))
}

// MARK: projects

func (r *Repl) changeDirectory(raw string) {
	path, ok := resolveDirectory(raw)
	if !ok {
		println2(c("  ✗ not a folder: "+raw, "31"))
		return
	}
	if err := os.Chdir(path); err != nil {
		println2(c("  ✗ can't open "+path, "31"))
		return
	}
	r.rebuild(false)
	r.refreshGit()
	agents := "no AGENTS.md — /init"
	if _, ok := projectInstructions(); ok {
		agents = "AGENTS.md loaded"
	}
	println2(c("  📁 "+r.projectLabel()+"  ·  new conversation  ·  "+agents, "90"))
}

func (r *Repl) openProject() {
	var path string
	pick := func() bool {
		println2(c("  opening the folder picker…", "90"))
		p, ok := chooseFolder(cwd())
		if !ok {
			println2(c("  no folder chosen", "90"))
			return false
		}
		resolved, ok := resolveDirectory(p)
		if !ok {
			println2(c("  ✗ not a folder: "+p, "31"))
			return false
		}
		path = resolved
		return true
	}
	if len(r.cfg.Projects) == 0 {
		if !pick() {
			return
		}
	} else {
		rows := []string{"📂 Choose a folder in File Explorer…"}
		search := []string{"explorer choose folder"}
		for _, p := range r.cfg.Projects {
			rows = append(rows, padRight(p.Name, 24)+"  "+c(abbreviatePath(p.Path), "90"))
			search = append(search, p.Name+" "+p.Path)
		}
		i := pickList("Projects", rows, search, 0)
		switch {
		case i < 0:
			return
		case i == 0:
			if !pick() {
				return
			}
		default:
			p := r.cfg.Projects[i-1]
			resolved, ok := resolveDirectory(p.Path)
			if !ok {
				println2(c("  ✗ "+p.Path+" no longer exists — /project remove "+p.Name, "31"))
				return
			}
			path = resolved
		}
	}
	known := false
	for _, p := range r.cfg.Projects {
		if samePath(p.Path, path) {
			known = true
		}
	}
	if !known {
		r.addProject(path)
	}
	r.changeDirectory(path)
	// New folder without instructions: offer to write AGENTS.md right away.
	if _, ok := projectInstructions(); !ok {
		a := strings.ToLower(askLine(c(fmt.Sprintf("  Create AGENTS.md in %s now with %s · %s? [Y/n] ", r.projectLabel(), r.provider.ID, r.model), "1")))
		if a == "" || a == "y" || a == "yes" {
			r.initAgentsWithModel()
		}
	}
}

func (r *Repl) projectCommand(arg string) {
	sub, rest, _ := strings.Cut(arg, " ")
	rest = strings.TrimSpace(rest)
	switch sub {
	case "add":
		if rest == "" {
			rest = cwd()
		}
		r.addProject(rest)
	case "remove", "rm":
		target := rest
		if target == "" {
			target = cwd()
		}
		resolved, _ := resolveDirectory(target)
		var kept []SavedProject
		for _, p := range r.cfg.Projects {
			if p.Name != target && !samePath(p.Path, target) && (resolved == "" || !samePath(p.Path, resolved)) {
				kept = append(kept, p)
			}
		}
		if len(kept) == len(r.cfg.Projects) {
			println2(c("  no saved project matches "+target, "90"))
			return
		}
		r.cfg.Projects = kept
		r.cfg.save()
		println2(c("  removed "+target, "90"))
	default:
		println2(c("  usage: /project add [path] · /project remove [name]", "33"))
	}
}

func (r *Repl) addProject(raw string) {
	path, ok := resolveDirectory(raw)
	if !ok {
		println2(c("  ✗ not a folder: "+raw, "31"))
		return
	}
	for _, p := range r.cfg.Projects {
		if samePath(p.Path, path) {
			println2(c("  already saved", "90"))
			return
		}
	}
	base := filepath.Base(path)
	name := base
	for n := 2; ; n++ {
		taken := false
		for _, p := range r.cfg.Projects {
			if p.Name == name {
				taken = true
			}
		}
		if !taken {
			break
		}
		name = fmt.Sprintf("%s-%d", base, n)
	}
	r.cfg.Projects = append(r.cfg.Projects, SavedProject{name, path})
	sortProjects(r.cfg.Projects)
	r.cfg.save()
	println2(c("  ✓ saved project "+name+" → "+abbreviatePath(path), "32"))
}

// initAgents writes AGENTS.md from the build files; `/init ai` hands the job to the model instead.
func (r *Repl) initAgents(arg string) {
	if arg == "ai" {
		r.initAgentsWithModel()
		return
	}
	path := filepath.Join(cwd(), agentsFileName)
	if _, err := os.Stat(path); err == nil {
		println2(c("  AGENTS.md already exists — left as is (/init ai updates it with the model)", "33"))
		return
	}
	if err := os.WriteFile(path, []byte(agentsScaffold(cwd())), 0o644); err != nil {
		println2(c("  ✗ can't write AGENTS.md: "+err.Error(), "31"))
		return
	}
	r.rebuild(true)
	if r.chat != nil {
		r.chat.reset() // pick up the new instructions
	}
	println2(c("  ✓ AGENTS.md created from the build files — fill in ## Notes", "32"))
}

func (r *Repl) initAgentsWithModel() {
	path := filepath.Join(cwd(), agentsFileName)
	before, err := os.ReadFile(path)
	exists := err == nil
	verb := "writing"
	if exists {
		verb = "updating"
	}
	println2(c(fmt.Sprintf("  %s AGENTS.md with %s · %s…", verb, r.provider.ID, r.model), "90"))
	r.send(initPrompt(exists))
	after, err := os.ReadFile(path)
	if err == nil && string(after) != string(before) {
		r.rebuild(true)
		if r.chat != nil {
			r.chat.reset() // pick up the new instructions
		}
		done := "created"
		if exists {
			done = "updated"
		}
		println2(c("  ✓ AGENTS.md "+done+" — the agent follows it from now on", "32"))
	} else {
		println2(c("  AGENTS.md wasn't changed", "33"))
	}
}

// splitEditor turns $EDITOR such as `code --wait` into command and arguments; a value that is
// itself an existing path (C:\Program Files\…\editor.exe) stays whole.
func splitEditor(e string) []string {
	e = strings.TrimSpace(e)
	if _, err := os.Stat(e); err == nil {
		return []string{e}
	}
	if parts := strings.Fields(e); len(parts) > 0 {
		return parts
	}
	return []string{e}
}

func (r *Repl) systemPrompt(arg string) {
	path := userSystemPromptPath()
	switch arg {
	case "edit":
		os.MkdirAll(configDir(), 0o700)
		if _, err := os.Stat(path); err != nil {
			os.WriteFile(path, nil, 0o600)
		}
		if err := runEditor(path); err != nil {
			println2(c("  ✗ editor failed: "+err.Error()+" — set EDITOR to a command that blocks until you close the file (e.g. \"code --wait\")", "31"))
			return
		}
		r.rebuild(r.provider.ID == "claude")
		if userSystemPrompt() != "" {
			println2(c("  ✓ system prompt saved — used from the next message", "90"))
		} else {
			println2(c("  system prompt is empty", "90"))
		}
	case "off":
		os.Remove(path)
		r.rebuild(r.provider.ID == "claude")
		println2(c("  system prompt removed", "90"))
	default:
		if t := userSystemPrompt(); t != "" {
			println2(c("  "+path+":", "90"))
			println2(t)
		} else {
			println2(c("  no system prompt — /system edit writes one ("+path+")", "90"))
		}
	}
}

// MARK: providers + models

func (r *Repl) pickProvider(title string) (Provider, bool) {
	all := allProviders()
	var rows []string
	initial := 0
	for i, p := range all {
		dot := "○ "
		if isConnected(p) {
			dot = "● "
		}
		rows = append(rows, dot+p.Title)
		if p.ID == r.provider.ID {
			initial = i
		}
	}
	i := pickList(title, rows, nil, initial)
	if i < 0 {
		return Provider{}, false
	}
	return all[i], true
}

// login signs in to a provider. Returns false only when the user backs out of the provider list.
func (r *Repl) login(arg string) bool {
	var target Provider
	if arg == "" {
		p, ok := r.pickProvider("Sign in")
		if !ok {
			return false
		}
		target = p
	} else {
		p, ok := findProvider(arg)
		if !ok {
			println2(c("  unknown provider: "+arg, "31"))
			return true
		}
		target = p
	}
	if target.ID == "claude" {
		if claudeLogin() {
			cmdAccount()
		} else {
			println2(c("  ✗ not signed in to Claude — you're back in claudeline", "31"))
		}
		return true
	}
	if target.KeyURL != "" {
		println2("  Create a key at " + c(target.KeyURL, "4;36") + " (opening it now)")
		openURL(target.KeyURL)
	}
	r.connect(target.BaseURL, "")
	return true
}

func (r *Repl) logout(arg string) {
	p, ok := findProvider(arg)
	if !ok {
		println2(c("  usage: /logout <provider>", "33"))
		return
	}
	if p.ID == "claude" {
		claudeLogout()
	} else {
		secretDelete(p.ID)
	}
	if p.ID != "claude" {
		if _, ok := apiKey(p); ok {
			println2(c("  ✓ saved key removed, but "+p.Title+" is still connected through an environment variable — unset it", "33"))
			return
		}
	}
	println2(c("  ○ "+p.Title+" signed out", "90"))
}

func (r *Repl) switchProvider(arg string) {
	parts := strings.Fields(arg)
	if len(parts) > 0 && parts[0] == "add" {
		url := ""
		if len(parts) > 1 {
			url = parts[1]
		}
		r.connect("", url)
		return
	}
	if len(parts) > 0 && (parts[0] == "remove" || parts[0] == "rm") {
		if len(parts) != 2 {
			println2(c("  usage: /provider remove <name>", "33"))
			return
		}
		removed, err := removeCustomProvider(parts[1])
		switch {
		case err != nil:
			println2(c("  ✗ "+err.Error(), "31"))
		case !removed:
			println2(c("  no custom provider named "+parts[1], "33"))
		default:
			if r.provider.ID == parts[1] {
				r.provider, r.model = pClaude, r.modelFor(pClaude)
				r.rebuild(false)
			}
			println2(c("  removed "+parts[1]+" and its key", "90"))
		}
		return
	}
	var target Provider
	if arg == "" {
		p, ok := r.pickProvider("Provider")
		if !ok {
			return
		}
		target = p
	} else {
		p, ok := findProvider(arg)
		if !ok {
			println2(c("  unknown provider: "+arg, "31"))
			return
		}
		target = p
	}
	if !isConnected(target) {
		println2(c("  "+target.Title+" isn't connected yet", "33"))
		r.login(target.ID)
		if !isConnected(target) {
			return
		}
	}
	r.provider, r.model = target, r.modelFor(target)
	r.rebuild(false)
	println2(c("  switched to "+target.Title+" · "+r.model, "90"))
}

// connect: paste an API key (plus the endpoint URL for anything that isn't OpenAI, Gemini or
// OpenRouter). The key is tested, the models are detected, and you pick one.
func (r *Repl) connect(presetURL, argURL string) bool {
	if presetURL == "" {
		println2(c("  Paste an API key. OpenAI, Gemini and OpenRouter keys are recognised automatically;", "90"))
		println2(c("  for any other OpenAI-compatible API, give its URL too. Models are detected for you.", "90"))
	}
	key := askSecret("  API key (hidden): ")
	if key == "" {
		println2(c("  cancelled", "90"))
		return false
	}
	u := presetURL
	if u == "" {
		u = argURL
	}
	if u == "" {
		if b, _ := detectBuiltin(key, ""); b.ID == "openai" {
			// "sk-…" keys are used by OpenAI and by many other services.
			u = askLine(c("  Endpoint URL (Enter = OpenAI, or paste e.g. https://api.example.com/v1): ", "1"))
		}
	}
	println2(c("  checking the key and loading models…", "90"))
	res, err := connectAPI(context.Background(), key, u, nil)
	if err != nil {
		println2(c("  ✗ "+err.Error(), "31"))
		if _, builtin := detectBuiltin(key, u); u == "" || builtin {
			return false
		}
		var manual []string
		for _, m := range strings.Split(askLine(c("  This endpoint has no model list. Type model ids, comma-separated (Enter cancels): ", "1")), ",") {
			if m = strings.TrimSpace(m); m != "" {
				manual = append(manual, m)
			}
		}
		if len(manual) == 0 {
			println2(c("  cancelled", "90"))
			return false
		}
		if res, err = connectAPI(context.Background(), key, u, manual); err != nil {
			println2(c("  ✗ "+err.Error(), "31"))
			return false
		}
	}
	println2(c(fmt.Sprintf("  ✓ connected %s — %d models · key in %s, only on this PC", res.provider.Title, len(res.models), secretStoreName), "32"))
	if len(res.models) == 0 {
		return true
	}
	rows := make([]string, len(res.models))
	for i, m := range res.models {
		rows[i] = padRight(m, 34) + c(displayModelName(m), "90")
	}
	pick := pickList("Pick a model for "+res.provider.Title, rows, res.models, 0)
	if pick < 0 {
		println2(c("  connected — /model picks one", "90"))
		return true
	}
	r.provider, r.model = res.provider, res.models[pick]
	r.rebuild(false)
	println2(c("  using "+r.provider.ID+" · "+r.model+" — /model switches any time", "90"))
	return true
}

func (r *Repl) chooseModel(arg string) {
	if arg != "" {
		// "provider:model" switches both.
		if pid, m, ok := strings.Cut(arg, ":"); ok {
			if p, found := findProvider(pid); found {
				if !isConnected(p) {
					println2(c("  "+p.Title+" isn't connected — /login "+p.ID, "33"))
					return
				}
				r.provider, r.model = p, m
				r.rebuild(false)
				println2(c("  model: "+r.provider.ID+" · "+r.model, "90"))
				return
			}
		}
		r.model = arg
		r.rebuild(true)
		println2(c("  model: "+r.provider.ID+" · "+r.model, "90"))
		return
	}
	// One list with every model from every provider; picking one switches provider too.
	type entry struct {
		p     Provider
		model string
		label string
	}
	var entries []entry
	println2(c("  loading models…", "90"))
	for _, p := range allProviders() {
		if !isConnected(p) {
			entries = append(entries, entry{p, "", c("○ "+padRight(p.ID, 11)+" sign in to use "+p.Title+" models", "90")})
			continue
		}
		models, err := listModels(context.Background(), p)
		if err != nil {
			entries = append(entries, entry{p, "", c("✗ "+padRight(p.ID, 11)+" "+err.Error(), "31")})
			continue
		}
		for _, m := range models {
			mark := "  "
			if p.ID == r.provider.ID && m == r.model {
				mark = "● "
			}
			note := displayModelName(m)
			if p.ID == "claude" {
				note = claudeNotes[m]
			}
			entries = append(entries, entry{p, m, mark + padRight(p.ID, 11) + " " + padRight(m, 28) + c(note, "90")})
		}
	}
	rows, search := make([]string, len(entries)), make([]string, len(entries))
	initial := 0
	for i, e := range entries {
		rows[i] = e.label
		search[i] = e.p.ID + " " + e.model
		if e.model == "" {
			search[i] = e.p.ID + " sign in login"
		}
		if e.p.ID == r.provider.ID && e.model == r.model {
			initial = i
		}
	}
	i := pickList("Models", rows, search, initial)
	if i < 0 {
		return
	}
	picked := entries[i]
	if picked.model == "" {
		r.login(picked.p.ID)
		if isConnected(picked.p) {
			r.chooseModel("")
		}
		return
	}
	same := picked.p.ID == r.provider.ID
	r.provider, r.model = picked.p, picked.model
	r.rebuild(same)
	suffix := ""
	if !same {
		suffix = " · new conversation"
	}
	println2(c("  model: "+r.provider.ID+" · "+r.model+suffix, "90"))
}

func (r *Repl) printModels(arg string) {
	var targets []Provider
	if arg == "" {
		for _, p := range allProviders() {
			if isConnected(p) {
				targets = append(targets, p)
			}
		}
	} else if p, ok := findProvider(arg); ok {
		targets = []Provider{p}
	}
	if len(targets) == 0 {
		println2(c("  nothing connected — /login", "33"))
		return
	}
	for _, p := range targets {
		models, err := listModels(context.Background(), p)
		if err != nil {
			println2(c("  ✗ "+err.Error(), "31"))
			continue
		}
		println2(c(fmt.Sprintf("  %s — %d models", p.Title, len(models)), "1"))
		for _, m := range models {
			println2("    " + p.ID + ":" + m)
		}
	}
}
