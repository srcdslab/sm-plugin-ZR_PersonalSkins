#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>
#include <sdktools>
#include <cstrike>
#include <clientprefs>
#include <smlib>
#include <multicolors>
#include <zombiereloaded>
#include <utilshelper>

#define MAX_PERSONAL_CLASSES 	64

// Skins sold by a website: one row per skin, written by the site, read here.
#define DB_TABLE				"zr_personal_skins"
#define DB_CACHE_FILE			"data/zr_personal_skins_db.cache"
#define DB_CACHE_VERSION		1
#define DB_CACHE_END			0x534B494E	// Last value of the file: without it the file was cut
#define DB_RETRY_DELAY			60.0
#define DB_RETRY_DELAY_MAX		900.0
#define MAX_SKIN_FILES_LENGTH	6144
#define MANUAL_REFRESH_DELAY	10.0

// ConVars
ConVar g_cvZombies;
ConVar g_cvHumans;
ConVar g_cvFileSettingsPath;
ConVar g_cvDownListPath;
ConVar g_cvOverrideMethod;
ConVar g_cvDatabase;
ConVar g_cvRefreshInterval;
ConVar g_cvAutoSelect;
ConVar g_cvMaxDownloads;

// Classes management
ArrayList g_arClasses;

enum struct ClassData {
	int index;
	char identifier[64];
	bool needsModel;
	int team;
}

enum struct PlayerData
{
	bool hasPersonal;

	char modelZombie[PLATFORM_MAX_PATH];
	char modelHuman[PLATFORM_MAX_PATH];

	int endZombie;
	int endHuman;

	// Row of the database skin in use, 0 when the skin comes from the file
	int idZombie;
	int idHuman;

	void Reset()
	{
		this.hasPersonal = false;
		this.modelZombie[0] = '\0';
		this.modelHuman[0] = '\0';
		this.endZombie = 0;
		this.endHuman = 0;
		this.idZombie = 0;
		this.idHuman = 0;
	}
}

PlayerData g_PlayerData[MAXPLAYERS + 1];

enum struct DatabaseSkin
{
	int id;
	int accountId;
	int team;			// ZR_CLASS_TEAM_ZOMBIES / ZR_CLASS_TEAM_HUMANS
	int expires;		// Unix timestamp, 0 = never
	int deliveredAt;	// When the player first got it in game, 0 = not yet
	char name[64];
	char model[PLATFORM_MAX_PATH];
}

// What a model of the database can be used for on the current map
enum ModelState
{
	ModelState_Unusable,	// Files missing on the server or invalid path
	ModelState_NoRoom,		// The downloads table has no room left for its files on this map
	ModelState_NextMap,		// Players in game don't have the files: they get them on the next map change
	ModelState_Ready
}

// Skins of the database. Kept when the map changes and when a query fails.
Database g_hDatabase;
ArrayList g_arDatabaseSkins;	// DatabaseSkin, oldest first
ArrayList g_arDatabaseFiles;	// Same index: the files players download, one per line
StringMap g_smModelStates;		// Model path -> ModelState, for the current map
Handle g_hRetryTimer;
bool g_bConnecting;
int g_iDatabaseFailures;		// In a row
bool g_bDatabaseLoaded;
bool g_bClientSeen;				// A player connected on this map: too late to add downloads
int g_iDownloadsAdded;			// Files added to the downloads table on this map
float g_fLastManualRefresh;

// File paths
char g_sFileSettingsPath[PLATFORM_MAX_PATH];

// Data storage
KeyValues g_hKV;
bool g_bLateLoad;

public Plugin myinfo =
{
	name = "[ZR] Personal Skins",
	description = "Gives a personal human or zombie skin",
	author = "FrozDark, maxime1907, .Rushaway, Dolly, zaCade",
	version = "3.1.0",
	url = ""
};

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	RegPluginLibrary("ZR_PersonalSkins");
	g_bLateLoad = late;
	return APLRes_Success;
}

public void OnPluginStart()
{
	LoadTranslations("zr_personal_skins.phrases");

	// Configuration paths
	g_cvDownListPath 		= CreateConVar("zr_personalskins_downloadslist", "addons/sourcemod/configs/zr_personalskins_downloadslist.txt", "Config path of the download list", FCVAR_NONE);
	g_cvFileSettingsPath 	= CreateConVar("zr_personalskins_skinslist", "addons/sourcemod/data/zr_personal_skins.txt", "Config path of the skin settings", FCVAR_NONE);

	// Feature toggles
	g_cvZombies = CreateConVar("zr_personalskins_zombies_enable", "1", "Enable personal skin pickup for Zombies", _, true, 0.0, true, 1.0);
	g_cvHumans 	= CreateConVar("zr_personalskins_humans_enable", "1", "Enable personal skin pickup for Humans", _, true, 0.0, true, 1.0);
	g_cvOverrideMethod = CreateConVar("zr_personalskins_override_method", "1", "Override method: 0=class attributes only, 1=spawn/infection events (overrides shop skins)", _, true, 0.0, true, 1.0);

	// Database
	g_cvDatabase = CreateConVar("zr_personalskins_database", "", "Section of databases.cfg to also read personal skins from (table zr_personal_skins). Empty = only use the skinslist file", FCVAR_NONE);
	g_cvRefreshInterval = CreateConVar("zr_personalskins_refresh_interval", "300", "Seconds between two reads of the database during a map (0 = only on map start and with zr_pskins_refresh)", _, true, 0.0);
	g_cvAutoSelect = CreateConVar("zr_personalskins_autoselect", "1", "Select the personal class for the player the first time a skin of the database is delivered", _, true, 0.0, true, 1.0);
	g_cvMaxDownloads = CreateConVar("zr_personalskins_max_downloads", "4096", "Most files the skins of the database can add to the downloads table, which every plugin shares and which holds 8192 files. The oldest skins go first", _, true, 0.0);

	ResetDatabaseSkins();
	g_smModelStates = new StringMap();

	g_cvDatabase.AddChangeHook(OnDatabaseConVarChange);
	g_cvFileSettingsPath.AddChangeHook(OnConVarChange);
	g_cvFileSettingsPath.GetString(g_sFileSettingsPath, sizeof(g_sFileSettingsPath));

	RegAdminCmd("zr_pskins_reload", Command_Reload, ADMFLAG_ROOT);
	RegAdminCmd("zr_pskins_refresh", Command_Refresh, ADMFLAG_ROOT, "Read the personal skins of the database again");
	RegConsoleCmd("sm_pskin", Command_pSkin);

	HookEvent("player_spawn", Event_PlayerSpawn);

	AutoExecConfig(true, "zr_personal_skins", "zombiereloaded");

	// Late load: players already in game missed the downloads added from now on
	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientConnected(i) && !IsFakeClient(i))
		{
			g_bClientSeen = true;
			break;
		}
	}
}

public void OnMapStart()
{
	// Before anyone connects to the new map: every known skin becomes a download
	delete g_smModelStates;
	g_smModelStates = new StringMap();
	g_iDownloadsAdded = 0;
	RegisterDatabaseModels();
}

public void OnMapEnd()
{
	// Reset cvars on map change
	g_cvZombies.IntValue = 1;
	g_cvHumans.IntValue = 1;

	g_bClientSeen = false;
	g_fLastManualRefresh = 0.0;
}

public void OnClientConnected(int client)
{
	if (!IsFakeClient(client))
		g_bClientSeen = true;
}

public void OnClientDisconnect(int client)
{
	g_PlayerData[client].Reset();
}

public void Event_PlayerSpawn(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client <= 0 || !IsClientInGame(client))
		return;

	CreateTimer(0.6, Timer_ApplyPersonalSkin, GetClientUserId(client));
}

public void ZR_OnClientInfected(int client, int attacker, bool motherInfect, bool respawnOverride, bool respawn)
{
	if (!g_cvOverrideMethod.BoolValue)
		return;

	CreateTimer(0.6, Timer_ApplyPersonalSkin, GetClientUserId(client));
}

public Action Timer_ApplyPersonalSkin(Handle timer, int userid)
{
	int client = GetClientOfUserId(userid);
	if (client <= 0 || !IsClientInGame(client) || !IsPlayerAlive(client))
		return Plugin_Stop;

	DeliverDatabaseSkins(client);

	if (g_cvOverrideMethod.BoolValue)
		ApplyPersonalSkin(client);

	return Plugin_Stop;
}

public void ZR_OnClassLoaded()
{
	delete g_arClasses;

	delete g_hKV;
	g_hKV = new KeyValues("SkinSettings");

	if (!g_hKV.ImportFromFile(g_sFileSettingsPath))
	{
		delete g_hKV;
		SetFailState("[ZR-Personal Skins] File '%s' not found!", g_sFileSettingsPath);
		return;
	}

	g_arClasses = new ArrayList(ByteCountToCells(256));

	if (g_hKV.JumpToKey("Classes") && g_hKV.GotoFirstSubKey())
	{
		do
		{
			char identifier[sizeof(ClassData::identifier)];
			g_hKV.GetSectionName(identifier, sizeof(identifier));

		int index = ZR_GetClassByIdentifier(identifier, ZR_CLASS_CACHE_ORIGINAL);
		if (index == -1)
		{
			g_hKV.SetString("personal", "yes");
			index = ZR_RegClassIndex(g_hKV);
			if (index == -1)
			{
				LogError("[ZR-Personal Skins] Failed to register class: %s", identifier);
				continue;
			}
		}

			ClassData class;
			class.index = index;
			strcopy(class.identifier, sizeof(identifier), identifier);
			class.team = -1;
			g_arClasses.PushArray(class);

		} while (g_hKV.GotoNextKey());
	}

	g_hKV.Rewind();

	if (!g_hKV.JumpToKey("zr_personal_classes"))
	{
		delete g_hKV;
		delete g_arClasses;
		SetFailState("[ZR-Personal Skins] Could not find section \"zr_personal_classes\" in data file.");
		return;
	}

	if (!g_hKV.GotoFirstSubKey(.keyOnly=false))
	{
		delete g_hKV;
		delete g_arClasses;
		SetFailState("[ZR-Personal Skins] Could not find any class in personal classes section in data file.");
		return;
	}

	do
	{
		char classIdentifier[32];
		g_hKV.GetSectionName(classIdentifier, sizeof(classIdentifier));

		int teamIndex = g_hKV.GetNum(NULL_STRING, -1); // -1: force class model, 0/1: use personal model (zombie/human)
		if (teamIndex != -1 && teamIndex != ZR_CLASS_TEAM_ZOMBIES && teamIndex != ZR_CLASS_TEAM_HUMANS)
		{
			LogError("[ZR-Personal Skins] Skipping class %s - invalid team index: %d", classIdentifier, teamIndex);
			continue;
		}

		int classIndex = ZR_GetClassByIdentifier(classIdentifier, ZR_CLASS_CACHE_ORIGINAL);
		if (classIndex == -1)
		{
			LogError("[ZR-Personal Skins] Class %s not found in ZR class cache", classIdentifier);
			continue;
		}

		bool needsModel = teamIndex != -1;
		bool found = false;
		for (int i = 0; i < g_arClasses.Length; i++)
		{
			ClassData class;
			g_arClasses.GetArray(i, class, sizeof(class));
			if (class.index == classIndex)
			{
				found = true;
				class.needsModel = needsModel;
				class.team = teamIndex;
				g_arClasses.SetArray(i, class, sizeof(class));
				break;
			}
		}

		if (!found)
		{
			ClassData class;
			class.index = classIndex;
			class.needsModel = needsModel;
			strcopy(class.identifier, sizeof(ClassData::identifier), classIdentifier);
			class.team = teamIndex;
			g_arClasses.PushArray(class, sizeof(class));
		}
	} while (g_hKV.GotoNextKey(.keyOnly = false));

	if (!g_arClasses.Length)
	{
		delete g_arClasses;
		delete g_hKV;
		SetFailState("[ZR-Personal Skins] Could not find any class to create");
		return;
	}
}

public void OnConfigsExecuted()
{
	char downloadPath[PLATFORM_MAX_PATH];
	g_cvDownListPath.GetString(downloadPath, sizeof(downloadPath));

	if (FileExists(downloadPath, false))
		File_ReadDownloadList(downloadPath);
	else
		LogError("[ZR-Personal Skins] Downloadslist '%s' not found", downloadPath);

	if (!g_bDatabaseLoaded)
		LoadDatabaseCache();

	// Reloaded during a map: ZR loaded its classes before and won't tell again until the next map
	if (g_bLateLoad && g_hKV == null && ZR_IsValidClassIndex(0))
	{
		ZR_OnClassLoaded();

		for (int i = 1; i <= MaxClients; i++)
		{
			if (IsClientInGame(i) && IsClientAuthorized(i))
				LoadClientSkins(i);
		}
	}

	LoadDatabaseSkins();

	if (g_cvRefreshInterval.FloatValue > 0.0)
		CreateTimer(g_cvRefreshInterval.FloatValue, Timer_RefreshDatabase, _, TIMER_REPEAT | TIMER_FLAG_NO_MAPCHANGE);
}

public void OnConVarChange(ConVar convar, const char[] oldValue, const char[] newValue)
{
	ZR_OnClassLoaded();
}

// Commands
public Action Command_Reload(int client, int args)
{
	if (g_hKV == null)
		return Plugin_Handled;

	ZR_OnClassLoaded();

	CReplyToCommand(client, "{green}[ZR] {default}%t", "Skins Reloaded");
	LogAction(-1, -1, "[ZR-PersonalSkin] %L Reloaded the Personal-Skin List.", client);
	return Plugin_Handled;
}

// Sent by the website through RCON right after a purchase
public Action Command_Refresh(int client, int args)
{
	char section[64];
	g_cvDatabase.GetString(section, sizeof(section));

	if (section[0] == '\0')
	{
		ReplyToCommand(client, "[ZR] zr_personalskins_database is empty.");
		return Plugin_Handled;
	}

	LoadDatabaseSkins();
	ReplyToCommand(client, "[ZR] Reading the personal skins of the database.");
	return Plugin_Handled;
}

public Action Command_pSkin(int client, int args)
{
	if (!client)
		return Plugin_Handled;

	if (g_PlayerData[client].hasPersonal)
	{
		ZR_MenuClass(client);
		return Plugin_Handled;
	}

	char name[64];
	if (GetNextMapSkin(client, name, sizeof(name)))
	{
		CReplyToCommand(client, "{green}[ZR] {default}%t", "Skin Next Map", name);
		return Plugin_Handled;
	}

	CReplyToCommand(client, "{green}[ZR] {default}%t", "No Personal Skin");

	// Someone who just bought one: don't make them wait for the next read
	if (GetGameTime() - g_fLastManualRefresh >= MANUAL_REFRESH_DELAY)
	{
		g_fLastManualRefresh = GetGameTime();
		LoadDatabaseSkins();
	}

	return Plugin_Handled;
}

// Grant class access before ZR validates permissions
public void OnClientPostAdminFilter(int client)
{
	LoadClientSkins(client);
}

// Reads the skins of a player from the file, then from the database (which wins), and gives access to the matching classes
void LoadClientSkins(int client)
{
	g_PlayerData[client].Reset();

	if (g_hKV == null || g_arClasses == null || IsFakeClient(client))
		return;

	bool fileZombie, fileHuman;
	bool hasFileClasses = LoadClientFileSkins(client, fileZombie, fileHuman);
	LoadClientDatabaseSkins(client);

	bool databaseZombie = g_PlayerData[client].idZombie != 0;
	bool databaseHuman = g_PlayerData[client].idHuman != 0;

	for (int i = 0; i < g_arClasses.Length; i++)
	{
		ClassData class;
		g_arClasses.GetArray(i, class, sizeof(class));

		bool allowed;
		if (class.needsModel)
		{
			if (class.team == ZR_CLASS_TEAM_ZOMBIES)
				allowed = databaseZombie || (hasFileClasses && fileZombie);
			else if (class.team == ZR_CLASS_TEAM_HUMANS)
				allowed = databaseHuman || (hasFileClasses && fileHuman);
		}
		else if (hasFileClasses)
		{
			char value[2];
			g_hKV.GetString(class.identifier, value, sizeof(value));
			allowed = value[0] && StringToInt(value) > 0;
		}

		// Also takes the class back when the skin expired or was removed
		ZR_SetClientClassPersonal(client, class.index, allowed);

		if (allowed)
			g_PlayerData[client].hasPersonal = true;
	}
}

// Returns true when the player has a "Classes" section, which g_hKV is then left on
bool LoadClientFileSkins(int client, bool &hasZombie, bool &hasHuman)
{
	char steamID[24], ip[16];

	if (!GetClientIP(client, ip, sizeof(ip), true) || !GetClientAuthId(client, AuthId_Steam2, steamID, sizeof(steamID)))
		return false;

	g_hKV.Rewind();

	if (!g_hKV.JumpToKey(steamID) && !g_hKV.JumpToKey(ip))
		return false;

	hasZombie = g_cvZombies.BoolValue && ValidatePersonalSkin("ModelZombie", "end_zombie", g_PlayerData[client].modelZombie, sizeof(PlayerData::modelZombie), g_PlayerData[client].endZombie);
	hasHuman = g_cvHumans.BoolValue && ValidatePersonalSkin("ModelHuman", "end_human", g_PlayerData[client].modelHuman, sizeof(PlayerData::modelHuman), g_PlayerData[client].endHuman);

	if (hasZombie || hasHuman)
		g_PlayerData[client].hasPersonal = true;

	return g_hKV.JumpToKey("Classes");
}

// Validate personal skin availability and expiration
bool ValidatePersonalSkin(const char[] modelKey, const char[] endKey, char[] model, int maxlen, int &endTime)
{
	g_hKV.GetString(modelKey, model, maxlen);
	endTime = g_hKV.GetNum(endKey, 0);

	if (model[0] == '\0' || IsExpired(endTime) || !IsModelFile(model))
	{
		model[0] = '\0';
		endTime = 0;
		return false;
	}

	if (!IsModelPrecached(model))
		PrecacheModel(model, false);

	return true;
}

bool IsExpired(int endTime)
{
	return endTime != 0 && endTime <= GetTime();
}

/* ============================================================================
 *  Database skins
 * ========================================================================== */

public void OnDatabaseConVarChange(ConVar convar, const char[] oldValue, const char[] newValue)
{
	if (strcmp(oldValue, newValue) == 0)
		return;

	delete g_hDatabase;
	ResetDatabaseSkins();
	g_bDatabaseLoaded = false;
	g_iDatabaseFailures = 0;
}

void ResetDatabaseSkins()
{
	delete g_arDatabaseSkins;
	delete g_arDatabaseFiles;
	g_arDatabaseSkins = new ArrayList(sizeof(DatabaseSkin));
	g_arDatabaseFiles = new ArrayList(ByteCountToCells(MAX_SKIN_FILES_LENGTH));
}

public Action Timer_RefreshDatabase(Handle timer)
{
	// While the database is down, the retry timer decides
	if (g_hRetryTimer == null)
		LoadDatabaseSkins();

	return Plugin_Continue;
}

public Action Timer_RetryDatabase(Handle timer)
{
	g_hRetryTimer = null;
	LoadDatabaseSkins();
	return Plugin_Stop;
}

// Each try can hold SourceMod's only database thread until it times out: wait longer after every failure.
// Only the first one is logged.
void OnDatabaseFailure(const char[] format, any ...)
{
	if (!g_iDatabaseFailures++)
	{
		char message[512];
		VFormat(message, sizeof(message), format, 2);
		LogError("[ZR-Personal Skins] %s (will keep trying)", message);
	}

	if (g_hRetryTimer != null)
		return;

	float delay = DB_RETRY_DELAY;
	for (int i = 1; i < g_iDatabaseFailures && delay < DB_RETRY_DELAY_MAX; i++)
		delay *= 2.0;

	g_hRetryTimer = CreateTimer(delay < DB_RETRY_DELAY_MAX ? delay : DB_RETRY_DELAY_MAX, Timer_RetryDatabase);
}

// Connects if needed, then reads the table
void LoadDatabaseSkins()
{
	char section[64];
	g_cvDatabase.GetString(section, sizeof(section));

	if (section[0] == '\0')
		return;

	if (g_hDatabase != null)
	{
		QueryDatabaseSkins();
		return;
	}

	if (g_bConnecting)
		return;

	if (!SQL_CheckConfig(section))
	{
		LogError("[ZR-Personal Skins] Section \"%s\" not found in databases.cfg", section);
		return;
	}

	DataPack pack = new DataPack();
	pack.WriteString(section);

	g_bConnecting = true;
	Database.Connect(OnDatabaseConnected, section, pack);
}

public void OnDatabaseConnected(Database db, const char[] error, DataPack pack)
{
	g_bConnecting = false;

	char section[64], current[64];
	pack.Reset();
	pack.ReadString(section, sizeof(section));
	delete pack;

	g_cvDatabase.GetString(current, sizeof(current));

	// The cvar changed while connecting
	if (strcmp(section, current) != 0)
	{
		delete db;
		LoadDatabaseSkins();
		return;
	}

	if (db == null)
	{
		OnDatabaseFailure("Could not connect to database \"%s\": %s", section, error);
		return;
	}

	delete g_hDatabase;
	g_hDatabase = db;

	char driver[16];
	db.Driver.GetIdentifier(driver, sizeof(driver));
	bool isMySQL = strcmp(driver, "mysql") == 0;

	if (isMySQL)
		db.SetCharset("utf8mb4");

	char query[768];
	FormatEx(query, sizeof(query),
		"CREATE TABLE IF NOT EXISTS %s ("
		... "id INTEGER NOT NULL PRIMARY KEY, "
		... "account_id INTEGER NOT NULL, "
		... "team INTEGER NOT NULL, "
		... "name VARCHAR(128) NOT NULL, "
		... "model VARCHAR(255) NOT NULL, "
		... "files TEXT NOT NULL, "
		... "expires INTEGER NOT NULL DEFAULT 0, "
		... "delivered_at INTEGER NOT NULL DEFAULT 0)%s",
		DB_TABLE, isMySQL ? " ENGINE=InnoDB DEFAULT CHARSET=utf8mb4" : "");
	db.Query(OnDatabaseTableCreated, query);
}

public void OnDatabaseTableCreated(Database db, DBResultSet results, const char[] error, any data)
{
	// The user may not be allowed to create tables: the site can have done it
	if (results == null && !g_iDatabaseFailures)
		LogError("[ZR-Personal Skins] Could not create table %s: %s", DB_TABLE, error);

	if (g_hDatabase != null)
		QueryDatabaseSkins();
}

void QueryDatabaseSkins()
{
	char query[256];
	g_hDatabase.Format(query, sizeof(query),
		"SELECT id, account_id, team, name, model, files, expires, delivered_at FROM %s WHERE expires = 0 OR expires > %d ORDER BY id",
		DB_TABLE, GetTime());
	g_hDatabase.Query(OnDatabaseSkinsLoaded, query);
}

public void OnDatabaseSkinsLoaded(Database db, DBResultSet results, const char[] error, any data)
{
	// The database was changed by its cvar since the query was sent
	if (g_hDatabase == null)
		return;

	// The skins already known stay in use until a query works again
	if (results == null)
	{
		OnDatabaseFailure("Could not read table %s: %s", DB_TABLE, error);
		delete g_hDatabase;
		return;
	}

	if (g_iDatabaseFailures)
	{
		LogMessage("The database works again after %d failed tries", g_iDatabaseFailures);
		g_iDatabaseFailures = 0;
	}

	ArrayList previous = g_arDatabaseSkins;
	g_arDatabaseSkins = null;
	ResetDatabaseSkins();

	static char files[MAX_SKIN_FILES_LENGTH];

	while (results.FetchRow())
	{
		DatabaseSkin skin;
		skin.id = results.FetchInt(0);
		skin.accountId = results.FetchInt(1);
		skin.team = results.FetchInt(2) == CS_TEAM_T ? ZR_CLASS_TEAM_ZOMBIES : ZR_CLASS_TEAM_HUMANS;
		results.FetchString(3, skin.name, sizeof(DatabaseSkin::name));
		results.FetchString(4, skin.model, sizeof(DatabaseSkin::model));
		skin.expires = results.FetchInt(6);
		skin.deliveredAt = results.FetchInt(7);

		if (results.FetchSize(5) >= sizeof(files))
		{
			if (!g_smModelStates.ContainsKey(skin.model))
			{
				LogError("[ZR-Personal Skins] Skin #%d: the list of files is too long", skin.id);
				g_smModelStates.SetValue(skin.model, ModelState_Unusable);
			}
			continue;
		}
		results.FetchString(5, files, sizeof(files));

		// A delivery made while this query was running, or that could not be saved
		int known = FindDatabaseSkin(previous, skin.id);
		if (known != -1 && !skin.deliveredAt)
		{
			DatabaseSkin old;
			previous.GetArray(known, old, sizeof(old));
			if (old.deliveredAt && strcmp(old.model, skin.model) == 0)
			{
				skin.deliveredAt = old.deliveredAt;
				SaveDelivery(skin);
			}
		}

		g_arDatabaseSkins.PushArray(skin, sizeof(skin));
		g_arDatabaseFiles.PushString(files);
	}

	RegisterDatabaseModels();
	SaveDatabaseCache();

	for (int i = 1; i <= MaxClients; i++)
	{
		if (IsClientInGame(i) && !IsFakeClient(i) && IsClientAuthorized(i))
			UpdateClientDatabaseSkins(i, previous);
	}

	delete previous;
	g_bDatabaseLoaded = true;
}

// The last list read is kept on disk: after a restart the downloads are ready before
// the first player connects, and the skins still work while the database is down
void SaveDatabaseCache()
{
	char path[PLATFORM_MAX_PATH], temporary[PLATFORM_MAX_PATH], section[64];
	BuildPath(Path_SM, path, sizeof(path), DB_CACHE_FILE);
	FormatEx(temporary, sizeof(temporary), "%s.tmp", path);

	// Written next to the good copy, which is replaced only when the new one is complete
	File file = OpenFile(temporary, "wb");
	if (file == null)
	{
		LogError("[ZR-Personal Skins] Could not write '%s'", temporary);
		return;
	}

	g_cvDatabase.GetString(section, sizeof(section));
	file.WriteInt32(DB_CACHE_VERSION);
	file.WriteString(section, true);
	file.WriteInt32(g_arDatabaseSkins.Length);

	static char files[MAX_SKIN_FILES_LENGTH];

	for (int i = 0; i < g_arDatabaseSkins.Length; i++)
	{
		DatabaseSkin skin;
		g_arDatabaseSkins.GetArray(i, skin, sizeof(skin));
		g_arDatabaseFiles.GetString(i, files, sizeof(files));

		file.WriteInt32(skin.id);
		file.WriteInt32(skin.accountId);
		file.WriteInt32(skin.team);
		file.WriteInt32(skin.expires);
		file.WriteInt32(skin.deliveredAt);
		file.WriteString(skin.name, true);
		file.WriteString(skin.model, true);
		file.WriteString(files, true);
	}

	bool complete = file.WriteInt32(DB_CACHE_END) && file.Flush();
	delete file;

	// Windows doesn't rename over an existing file
	if (!complete || (!RenameFile(path, temporary) && (!DeleteFile(path) || !RenameFile(path, temporary))))
		LogError("[ZR-Personal Skins] Could not write '%s'", path);
}

void LoadDatabaseCache()
{
	// One byte more than what is written: a string that fills its buffer is read without its end
	char path[PLATFORM_MAX_PATH], section[64], cached[65];
	BuildPath(Path_SM, path, sizeof(path), DB_CACHE_FILE);

	g_cvDatabase.GetString(section, sizeof(section));
	if (section[0] == '\0' || !FileExists(path))
		return;

	File file = OpenFile(path, "rb");
	if (file == null)
		return;

	int version, count;
	if (!file.ReadInt32(version) || version != DB_CACHE_VERSION
		|| file.ReadString(cached, sizeof(cached)) == -1 || strcmp(cached, section) != 0
		|| !file.ReadInt32(count))
	{
		delete file;
		return;
	}

	static char files[MAX_SKIN_FILES_LENGTH + 1];
	char name[sizeof(DatabaseSkin::name) + 1], model[sizeof(DatabaseSkin::model) + 1];
	bool complete = true;

	for (int i = 0; complete && i < count; i++)
	{
		DatabaseSkin skin;
		if (!file.ReadInt32(skin.id) || !file.ReadInt32(skin.accountId) || !file.ReadInt32(skin.team)
			|| !file.ReadInt32(skin.expires) || !file.ReadInt32(skin.deliveredAt)
			|| file.ReadString(name, sizeof(name)) == -1
			|| file.ReadString(model, sizeof(model)) == -1
			|| file.ReadString(files, sizeof(files)) == -1)
		{
			complete = false;
			break;
		}

		strcopy(skin.name, sizeof(DatabaseSkin::name), name);
		strcopy(skin.model, sizeof(DatabaseSkin::model), model);
		g_arDatabaseSkins.PushArray(skin, sizeof(skin));
		g_arDatabaseFiles.PushString(files);
	}

	int end;
	complete = complete && file.ReadInt32(end) && end == DB_CACHE_END;
	delete file;

	if (!complete)
	{
		LogError("[ZR-Personal Skins] '%s' is incomplete, waiting for the database", path);
		ResetDatabaseSkins();
		return;
	}

	g_bDatabaseLoaded = true;
	RegisterDatabaseModels();
}

int FindDatabaseSkin(ArrayList skins, int id)
{
	return skins.FindValue(id, DatabaseSkin::id);
}

// The list changed while the player is in game
void UpdateClientDatabaseSkins(int client, ArrayList previous)
{
	int accountId = GetSteamAccountID(client);
	if (!accountId)
		return;

	// Bought during this map: tell the player when it can be worn
	if (g_bDatabaseLoaded)
	{
		for (int i = 0; i < g_arDatabaseSkins.Length; i++)
		{
			DatabaseSkin skin;
			g_arDatabaseSkins.GetArray(i, skin, sizeof(skin));

			if (skin.accountId == accountId && GetModelState(skin.model) == ModelState_NextMap && FindDatabaseSkin(previous, skin.id) == -1)
				CPrintToChat(client, "{green}[ZR] {default}%t", "Skin Next Map", skin.name);
		}
	}

	int oldZombie = g_PlayerData[client].idZombie;
	int oldHuman = g_PlayerData[client].idHuman;

	// Nothing to do for players who never had a skin of the database
	if (!oldZombie && !oldHuman && !HasDatabaseSkin(accountId))
		return;

	LoadClientSkins(client);

	if (!IsPlayerAlive(client) || (oldZombie == g_PlayerData[client].idZombie && oldHuman == g_PlayerData[client].idHuman))
		return;

	DeliverDatabaseSkins(client);
	ApplyPersonalSkin(client, ZR_GetActiveClass(client));
}

bool HasDatabaseSkin(int accountId)
{
	return g_arDatabaseSkins.FindValue(accountId, DatabaseSkin::accountId) != -1;
}

bool GetNextMapSkin(int client, char[] name, int maxlen)
{
	int accountId = GetSteamAccountID(client);

	for (int i = 0; accountId && i < g_arDatabaseSkins.Length; i++)
	{
		DatabaseSkin skin;
		g_arDatabaseSkins.GetArray(i, skin, sizeof(skin));

		if (skin.accountId == accountId && !IsExpired(skin.expires) && GetModelState(skin.model) == ModelState_NextMap)
		{
			strcopy(name, maxlen, skin.name);
			return true;
		}
	}

	return false;
}

void LoadClientDatabaseSkins(int client)
{
	int accountId = GetSteamAccountID(client);
	if (!accountId)
		return;

	// Oldest first: the last skin bought for a team is the one used
	for (int i = 0; i < g_arDatabaseSkins.Length; i++)
	{
		DatabaseSkin skin;
		g_arDatabaseSkins.GetArray(i, skin, sizeof(skin));

		if (skin.accountId != accountId || IsExpired(skin.expires) || GetModelState(skin.model) != ModelState_Ready)
			continue;

		if (skin.team == ZR_CLASS_TEAM_ZOMBIES)
		{
			if (!g_cvZombies.BoolValue)
				continue;

			strcopy(g_PlayerData[client].modelZombie, sizeof(PlayerData::modelZombie), skin.model);
			g_PlayerData[client].endZombie = skin.expires;
			g_PlayerData[client].idZombie = skin.id;
		}
		else
		{
			if (!g_cvHumans.BoolValue)
				continue;

			strcopy(g_PlayerData[client].modelHuman, sizeof(PlayerData::modelHuman), skin.model);
			g_PlayerData[client].endHuman = skin.expires;
			g_PlayerData[client].idHuman = skin.id;
		}

		g_PlayerData[client].hasPersonal = true;

		if (!IsModelPrecached(skin.model))
			PrecacheModel(skin.model, false);
	}
}

// First time a skin of the database can be worn: select its class, tell the player, note it for the site
void DeliverDatabaseSkins(int client)
{
	// ZR sets the classes saved in cookies when they load: selecting one before would be undone
	if (!AreClientCookiesCached(client))
		return;

	if (g_PlayerData[client].idZombie)
		DeliverDatabaseSkin(client, g_PlayerData[client].idZombie, ZR_CLASS_TEAM_ZOMBIES);

	if (g_PlayerData[client].idHuman)
		DeliverDatabaseSkin(client, g_PlayerData[client].idHuman, ZR_CLASS_TEAM_HUMANS);
}

void DeliverDatabaseSkin(int client, int id, int team)
{
	int index = FindDatabaseSkin(g_arDatabaseSkins, id);
	if (index == -1)
		return;

	DatabaseSkin skin;
	g_arDatabaseSkins.GetArray(index, skin, sizeof(skin));

	if (skin.deliveredAt)
		return;

	skin.deliveredAt = GetTime();
	g_arDatabaseSkins.SetArray(index, skin, sizeof(skin));

	// A class of the other team is worn as soon as the player changes side
	bool nextSpawn = g_cvAutoSelect.BoolValue && SelectPersonalClass(client, team)
		&& ZR_IsClientZombie(client) == (team == ZR_CLASS_TEAM_ZOMBIES);

	CPrintToChat(client, "{green}[ZR] {default}%t", nextSpawn ? "Skin Next Spawn" : "Skin Ready", skin.name);
	LogMessage("Delivered skin #%d \"%s\" to %L", skin.id, skin.name, client);

	SaveDelivery(skin);

	// Without this, a restart while the database is down would deliver it again
	SaveDatabaseCache();
}

void SaveDelivery(DatabaseSkin skin)
{
	if (g_hDatabase == null)
		return;

	char query[128];
	g_hDatabase.Format(query, sizeof(query), "UPDATE %s SET delivered_at = %d WHERE id = %d AND delivered_at = 0", DB_TABLE, skin.deliveredAt, skin.id);
	g_hDatabase.Query(OnDeliverySaved, query);
}

public void OnDeliverySaved(Database db, DBResultSet results, const char[] error, any data)
{
	if (results == null)
		LogError("[ZR-Personal Skins] Could not save a delivery: %s", error);
}

// Selects the first class of the team that shows the personal model, unless the player already uses one.
// Returns true when ZR only changes the class at the next spawn.
bool SelectPersonalClass(int client, int team)
{
	int selected = team == ZR_CLASS_TEAM_ZOMBIES ? ZR_GetZombieClass(client) : ZR_GetHumanClass(client);
	int personal = -1;

	for (int i = 0; i < g_arClasses.Length; i++)
	{
		ClassData class;
		g_arClasses.GetArray(i, class, sizeof(class));

		if (!class.needsModel || class.team != team)
			continue;

		if (class.index == selected)
			return false;

		if (personal == -1)
			personal = class.index;
	}

	return personal != -1 && ZR_SelectClientClass(client, personal) == ClassSelected_NextSpawn;
}

ModelState GetModelState(const char[] model)
{
	ModelState state;
	return g_smModelStates.GetValue(model, state) ? state : ModelState_Unusable;
}

// Works out what each model of the list can be used for on this map
void RegisterDatabaseModels()
{
	static char files[MAX_SKIN_FILES_LENGTH];
	int noRoom;

	for (int i = 0; i < g_arDatabaseSkins.Length; i++)
	{
		DatabaseSkin skin;
		g_arDatabaseSkins.GetArray(i, skin, sizeof(skin));

		// Missing files may have been added since: looked at again, without another error
		bool known = g_smModelStates.ContainsKey(skin.model);
		if (known && GetModelState(skin.model) != ModelState_Unusable)
			continue;

		g_arDatabaseFiles.GetString(i, files, sizeof(files));
		ModelState state = RegisterModel(skin, files, !known);
		g_smModelStates.SetValue(skin.model, state);

		if (state == ModelState_NoRoom)
			noRoom++;
	}

	if (noRoom)
		LogError("[ZR-Personal Skins] No room in the downloads table for %d models (%d files already added, see zr_personalskins_max_downloads): they can't be worn on this map", noRoom, g_iDownloadsAdded);
}

ModelState RegisterModel(DatabaseSkin skin, const char[] files, bool logErrors)
{
	ArrayList list = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
	ModelState state = ModelState_Ready;
	int missing;	// Files not in the downloads table yet
	int downloads = FindStringTable("downloadables");
	char file[PLATFORM_MAX_PATH];

	for (int start = 0; files[start] != '\0';)
	{
		int length = SplitString(files[start], "\n", file, sizeof(file));
		if (length == -1)
		{
			strcopy(file, sizeof(file), files[start]);
			start = strlen(files);
		}
		else
			start += length;

		TrimString(file);
		if (file[0] == '\0')
			continue;

		if (!IsSkinFile(file) || !FileExists(file, true))
		{
			if (logErrors)
				LogError("[ZR-Personal Skins] Skin #%d \"%s\": file '%s' is missing on the server or not allowed", skin.id, skin.name, file);
			state = ModelState_Unusable;
			break;
		}

		if (FindStringIndex(downloads, file) == INVALID_STRING_INDEX)
			missing++;

		list.PushString(file);
	}

	if (state != ModelState_Unusable && (!IsModelFile(skin.model) || list.FindString(skin.model) == -1))
	{
		if (logErrors)
			LogError("[ZR-Personal Skins] Skin #%d \"%s\": model '%s' is not in its list of files", skin.id, skin.name, skin.model);
		state = ModelState_Unusable;
	}

	// Players only download files when they connect or when the map changes
	if (state == ModelState_Ready && missing)
	{
		if (g_bClientSeen)
			state = ModelState_NextMap;
		// All its files or none: the engine only prints a warning when the table is full
		else if (g_iDownloadsAdded + missing > g_cvMaxDownloads.IntValue
			|| GetStringTableNumStrings(downloads) + missing > GetStringTableMaxStrings(downloads))
			state = ModelState_NoRoom;
		else
		{
			g_iDownloadsAdded += missing;
			for (int i = 0; i < list.Length; i++)
			{
				list.GetString(i, file, sizeof(file));
				AddFileToDownloadsTable(file);
			}
		}
	}

	delete list;
	return state;
}

// Only model and material files can be offered to players, whatever the table says
bool IsSkinFile(const char[] file)
{
	if (StrContains(file, "..") != -1 || StrContains(file, "\\") != -1)
		return false;

	int dot = FindCharInString(file, '.', true);
	if (dot == -1)
		return false;

	if (strncmp(file, "models/", 7) == 0)
		return StrEqual(file[dot], ".mdl") || StrEqual(file[dot], ".vvd") || StrEqual(file[dot], ".vtx") || StrEqual(file[dot], ".phy") || StrEqual(file[dot], ".ani");

	if (strncmp(file, "materials/", 10) == 0)
		return StrEqual(file[dot], ".vmt") || StrEqual(file[dot], ".vtf");

	return false;
}

/* ============================================================================
 *  Applying the skin
 * ========================================================================== */

public void ZR_OnClassAttributesApplied(int &client, int &classIndex)
{
	if (!g_hKV)
		return;

	if (!g_PlayerData[client].hasPersonal || !IsValidClient(client) || !IsPlayerAlive(client))
		return;

	// Also runs with the override method, so a class change applies right away.
	// The spawn/infection timers then apply it again over shop skins.
	ApplyPersonalSkin(client, classIndex);
}

void ApplyPersonalSkin(int client, int classIndex = -1)
{
	if (!g_hKV || !g_PlayerData[client].hasPersonal || !IsValidClient(client) || !IsPlayerAlive(client))
		return;

	bool hasZombie = g_PlayerData[client].modelZombie[0] != '\0' && !IsExpired(g_PlayerData[client].endZombie);
	bool hasHuman = g_PlayerData[client].modelHuman[0] != '\0' && !IsExpired(g_PlayerData[client].endHuman);

	// Override method runs from spawn/infection timers: check the class the player
	// actually has, so picking a non personal class keeps that class model
	if (g_cvOverrideMethod.BoolValue)
		classIndex = ZR_GetActiveClass(client);

	if (classIndex == -1)
		return;

	ClassData targetClass;
	bool found = false;

	for (int i = 0; i < g_arClasses.Length; i++)
	{
		ClassData class;
		g_arClasses.GetArray(i, class, sizeof(class));
		if (class.index == classIndex)
		{
			targetClass = class;
			found = true;
			break;
		}
	}

	if (!found)
		return;

	// Skip if class doesn't need personal model
	if (!targetClass.needsModel)
		return;

	// Check if player has required personal model for this class
	bool hasRequiredModel = false;
	if (targetClass.team == ZR_CLASS_TEAM_ZOMBIES && hasZombie)
		hasRequiredModel = true;
	else if (targetClass.team == ZR_CLASS_TEAM_HUMANS && hasHuman)
		hasRequiredModel = true;

	if (!hasRequiredModel)
		return;

	int team = ZR_GetClassTeamID(classIndex, ZR_CLASS_CACHE_ORIGINAL);

	char thisModel[PLATFORM_MAX_PATH];
	switch (team)
	{
		case ZR_CLASS_TEAM_ZOMBIES:
		{
			if (!g_cvZombies.BoolValue)
				return;
			
			strcopy(thisModel, sizeof(thisModel), g_PlayerData[client].modelZombie);
		}
		case ZR_CLASS_TEAM_HUMANS:
		{
			if (!g_cvHumans.BoolValue)
				return;

			strcopy(thisModel, sizeof(thisModel), g_PlayerData[client].modelHuman);
		}
		default:
			return;
	}

	if (thisModel[0] == '\0')
		return;

	SetEntityModel(client, thisModel);
}

bool IsModelFile(char[] model)
{
	char buf[4];
	GetExtension(model, buf, sizeof(buf));
	return !strcmp(buf, "mdl", false);
}

void GetExtension(char[] path, char[] buffer, int size)
{
	int extpos = FindCharInString(path, '.', true);
	if (extpos == -1)
	{
		buffer[0] = '\0';
		return;
	}

	extpos++;
	strcopy(buffer, size, path[extpos]);
}
