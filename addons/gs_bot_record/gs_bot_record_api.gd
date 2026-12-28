extends RefCounted

## gs-bot-record's API level. The rule for bumping it is on [GSAddonApi].

# 1: the recorder, moved out of gs-bot (its API level 5) with every class name unchanged: GSBotDemoSchema, GSBotDemoEpisode,
#    GSBotDemoRecorder, GSBotDemoConfig (bind_cvars), GSBotDemoStore (from_config) and its Memory, Json and Sql stores.
# 2: GSBotDemoRecorder folds an episode in gs-sim's GSSimDemoTake (required: begin fails without it). Needs gs-core 68.
const LEVEL := 2
const OLDEST := 1
