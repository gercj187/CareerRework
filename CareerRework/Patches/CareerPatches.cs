//FILE:		CareerPatches.cs

using System;
using DV;
using DV.Common;
using DV.JObjectExtstensions;
using DV.Scenarios.Common;
using DV.ThingTypes;
using DV.ThingTypes.TransitionHelpers;
using DV.UserManagement;
using DV.Utils;
using HarmonyLib;
using UnityEngine;

namespace CareerRework
{
	// =========================
	// NEUE KARRIERE
	// =========================
	// Tutorial überspringen, Startgeld setzen, optionale Start-Lizenzen (gleichzeitige Aufträge) und die
	// CareerRework-Einstellungen ins neue Savegame schreiben.
	[HarmonyPatch(typeof(StartGameData_NewCareer), "PrepareNewSaveData")]
	internal static class Patch_StartGameData_NewCareer_PrepareNewSaveData
	{
		private static bool Prefix(ref SaveGameData saveGameData, out IDifficulty DifficultyToUse, IGameSession session, IDifficulty difficultyParams, bool skipTutorial)
		{
			if (saveGameData == null)
				saveGameData = SaveGameManager.MakeEmptySave();
			else
				saveGameData.Clear();

			// Im Hauptmenü sind die wirksamen Einstellungen die eigenen
			// eigene Kopie: Savegame-Werte (z. B. knownLicenses) landen nie in den lokalen Settings
			Main.Settings = Main.LocalSettings.Clone();
			var e = Main.E;

			saveGameData.SetString("Game_mode", session.GameMode);
			saveGameData.SetString("World", session.World);

			// Startuhrzeit: Startdatum des Spiels, volle Stunde aus den Einstellungen (24 = Mitternacht)
			var start = AStartGameData.BaseTimeAndDate.Date.AddHours(e.startHour % 24);
			saveGameData.SetDouble("Starting_time_and_date", start.ToOADate());

			if (difficultyParams != null)
			{
				DifficultyToUse = difficultyParams;
				DifficultyParamsSetter.SetDifficultyParams(difficultyParams);
			}
			else
			{
				DifficultyToUse = DifficultyParamsSetter.Standard;
				Debug.LogError("Unexpected state: difficultyParams are null for new career session. Using default values in attempt to recover.");
			}

			session.PerformGameplayEntryDifficultyCheck(DifficultyToUse);

			saveGameData.SetBool("Tutorial_01_completed", true);
			saveGameData.SetBool("Tutorial_02_completed", true);
			saveGameData.SetBool("Tutorial_03_completed", true);
			session.GameData.SetBool("Difficulty_picked", skipTutorial);

			saveGameData.SetFloat("Player_money", e.startingMoney);

			GameParams.StartingItemsType startingItems = Globals.G.GameParams.StartingItems;
			switch (startingItems)
			{
				case GameParams.StartingItemsType.Basic:
				case GameParams.StartingItemsType.Auto:
					saveGameData.SetInt("Starting_items", 0);
					break;
				case GameParams.StartingItemsType.Expanded:
					saveGameData.SetInt("Starting_items", 1);
					break;
				case GameParams.StartingItemsType.Engineer:
					saveGameData.SetInt("Starting_items", 2);
					break;
				default:
					Debug.LogError($"Unexpected state: Unhandled entry {startingItems}. Using basic starting items");
					saveGameData.SetInt("Starting_items", 0);
					break;
			}

			// Grundlizenz: ohne Lokführer-Lizenz ergibt eine Karriere keinen Sinn
			AddStartLicense(saveGameData, GeneralLicenseType.TrainDriver);

			// Start-Lizenzen (optional, nur Multiplayer ohne DVMultiplayerIP)
			bool startOptions = Main.StartLicenseOptionsAvailable;
			if (startOptions && e.startWithConcurrentJobs1)
				AddStartLicense(saveGameData, GeneralLicenseType.ConcurrentJobs1);
			if (startOptions && e.startWithConcurrentJobs1 && e.startWithConcurrentJobs2)
				AddStartLicense(saveGameData, GeneralLicenseType.ConcurrentJobs2);

			SaveState.WriteNewCareer(saveGameData);
			Main.Info($"New career: settings written to savegame ({e.startupMode}, {e.startingMoney:N0} $, start {e.startHour}:00).");
			return false;
		}

		private static void AddStartLicense(SaveGameData data, GeneralLicenseType type)
		{
			var license = LicenseRules.GL(type);
			if (license == null)
				return;

			data.AddToStringArray("Licenses_General", license.id, true);
			try
			{
				SingletonBehaviour<UnlockablesManager>.Instance?.UnlockThing(license);
			}
			catch { }
		}
	}

	// =========================
	// SPEICHERN: Einstellungen immer mitschreiben (Host / Einzelspieler)
	// =========================
	[HarmonyPatch(typeof(SaveGameManager), "Start")]
	internal static class Patch_SaveGameManager_Start
	{
		private static void Postfix(SaveGameManager __instance)
		{
			if (__instance == null)
				return;
			__instance.OnInternalDataUpdate -= OnInternalDataUpdate;
			__instance.OnInternalDataUpdate += OnInternalDataUpdate;
		}

		private static void OnInternalDataUpdate(SaveGameData data)
		{
			if (data == null || Mp.IsClient || !SaveState.Loaded)
				return;
			SaveState.Write(data);
		}
	}

	// =========================
	// WELT GELADEN / HAUPTMENÜ
	// =========================
	[HarmonyPatch(typeof(WorldStreamingInit), "Awake")]
	internal static class Patch_WorldStreamingInit_Awake
	{
		private static void Postfix()
		{
			Main.WorldActive = true;
			Main.FixSessionOptions();
			NewLicenseNotice.Hide();

			WorldStreamingInit.LoadingFinished -= OnLoadingFinished;
			WorldStreamingInit.LoadingFinished += OnLoadingFinished;

			CoroutineManager.Instance.Run(StarterLocos.SpawnAfterLoad());
		}

		private static void OnLoadingFinished()
		{
			WorldStreamingInit.LoadingFinished -= OnLoadingFinished;

			// Mods wie PassengerJobs registrieren Lizenzen teils erst jetzt → einmal nachziehen
			Main.ApplyAll();
			De2Blocker.Start();
		}
	}

	[HarmonyPatch(typeof(DV.UI.MainMenu), "Start")]
	internal static class Patch_MainMenu_Start
	{
		private static void Postfix()
		{
			Main.WorldActive = false;
			SaveState.Reset();
			ShopPrices.Clear();
			De2Blocker.Stop();
			SteamTools.Reset();
			Main.RestoreLocalSettings();
			LicenseList.Reset();
			NewLicenseNotice.Check();		// neue Lizenzen anderer Mods seit dem letzten Start? → Hinweis
		}
	}
}
