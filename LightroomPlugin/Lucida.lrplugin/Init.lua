local Paths = import 'LrPathUtils'
dofile(Paths.child(_PLUGIN.path, 'Bridge.lua')).startBackgroundDaemon()
