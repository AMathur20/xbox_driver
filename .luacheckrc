-- Luacheck configuration for Control4 Xbox Series X driver (xbox_driver).
-- Control4 OS 3.4.1+ / OS 4 runs LuaJIT locked to Lua 5.1 semantics.
std = "lua51"
max_line_length = 120

-- Globals provided by the DriverWorks runtime.
read_globals = {
	"C4",
	"Properties",
	"Variables",
	"C4SystemEvents",
	"PersistData",
}

-- DriverWorks entry points and CUSTOM_SELECT callbacks defined by driver.lua.
files["src/xbox_driver/driver.lua"] = {
	ignore = { "212" },
	globals = {
		"OnDriverInit",
		"OnDriverLateInit",
		"OnDriverDestroyed",
		"OnDriverRemovedFromProject",
		"ExecuteCommand",
		"OnPropertyChanged",
		"ReceivedFromProxy",
		"OnBindingChanged",
		"OnBindingValidate",
		"OnSystemEvent",
		"TestCondition",
		"ReceivedFromNetwork",
		"OnNetworkBindingChanged",
		"OnWatchedVariableChanged",
		"OnConnectionStatusChanged",
		"OnServerDataIn",
		"GetXboxAppsForProgramming",
	},
}

-- xbox/sg.lua advances cursor variables after every decoded field.
files["src/xbox_driver/xbox/sg.lua"] = {
	ignore = { "311" },
}

-- Reference test vectors have long hex literals.
files["tests/fixtures"] = {
	max_line_length = false,
}

-- driver_spec.lua dofile()s driver.lua, defining DriverWorks entry points as globals.
files["tests/spec/driver_spec.lua"] = {
	globals = {
		"OnDriverInit",
		"OnDriverLateInit",
		"OnDriverDestroyed",
		"OnDriverRemovedFromProject",
		"OnPropertyChanged",
		"OnBindingChanged",
		"OnWatchedVariableChanged",
		"OnConnectionStatusChanged",
		"ReceivedFromNetwork",
		"ReceivedFromProxy",
		"ExecuteCommand",
		"GetXboxAppsForProgramming",
	},
}

files["tests"] = {
	ignore = { "212", "631" },
	std = "+busted",
	globals = { "C4", "Properties", "Variables" },
	self = false,
}
