//FILE:		LicensePatches.cs

using System;
using System.Collections;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using DV;
using DV.Booklets;
using DV.RenderTextureSystem.BookletRender;
using DV.ServicePenalty.UI;
using DV.ThingTypes;
using HarmonyLib;
using UnityEngine;

namespace CareerRework
{
	// =========================
	// SPIELSTAND LADEN
	// =========================
	// Ersetzt LicenseManager.LoadData: Vanilla vergibt beim Laden die Tutorial-Lizenzen (TrainDriver, DE2,
	// FreightHaul …) gratis – CareerRework beginnt ohne Lizenzen. Zuerst werden die Einstellungen aus dem
	// Savegame gelesen, danach Preise und Voraussetzungen gesetzt.
	[HarmonyPatch(typeof(LicenseManager), nameof(LicenseManager.LoadData))]
	internal static class Patch_LicenseManager_LoadData
	{
		private static bool Prefix(LicenseManager __instance, SaveGameData data)
		{
			if (data == null)
			{
				Main.Warn("LicenseManager.LoadData received null SaveGameData.");
				return false;
			}

			SaveState.Read(data);

			// Werte VOR dem Erwerb setzen: das Spiel summiert Copay und Zeitbonus beim Erwerb auf
			LicenseRules.Apply(Main.E);

			var types = Globals.G.Types;
			Patch_EnforceLicenseValues.Suspended = true;		// Werte stehen schon – nicht pro Lizenz erneut setzen
			try
			{
				foreach (var l in FromIds(data.GetStringArray("Licenses_General"), types.generalLicenses))
					__instance.AcquireGeneralLicense(l);
				foreach (var l in FromIds(data.GetStringArray("Licenses_Jobs"), types.jobLicenses))
					__instance.AcquireJobLicense(l);
			}
			finally
			{
				Patch_EnforceLicenseValues.Suspended = false;
			}
			foreach (var g in FromIds(data.GetStringArray("Garages"), types.garages))
				__instance.UnlockGarage(g);

			return false;
		}

		// zuletzt: falls andere Mods beim Laden ihre Lizenzwerte setzen, gelten danach trotzdem unsere
		[HarmonyPriority(Priority.Last)]
		private static void Postfix()
		{
			Main.ApplyAll();
			Mp.BroadcastSettings();		// Host: bereits verbundene Clients bekommen die Werte dieses Spielstands
		}

		private static List<T> FromIds<T>(IEnumerable<string>? ids, List<T> source) where T : Thing_v2
		{
			var result = new List<T>();
			if (ids == null)
				return result;

			Dictionary<string, T>? byId = null;
			foreach (string id in ids)
			{
				byId ??= source.Where(t => t != null).GroupBy(t => t.id).ToDictionary(g => g.Key, g => g.First());
				if (byId.TryGetValue(id, out var t))
					result.Add(t);
				else
					Main.Warn($"Unknown {typeof(T).Name} ID in save file: {id}");
			}
			return result;
		}
	}

	// =========================
	// WERTE VOR JEDER VERWENDUNG ERNEUT SETZEN
	// =========================
	// Manche Mods (z. B. solche mit eigenem Preis in ihren Settings) schreiben Preis/Copay ihrer Lizenzen selbst –
	// beim Laden des Spielstands und teils später noch einmal. Statt auf die Ladereihenfolge zu hoffen, setzt
	// CareerRework seine Werte direkt bevor das Spiel sie liest: Lizenzliste öffnen, Bezahlbildschirm, Erwerb
	// (Copay/Zeitbonus werden beim Erwerb aufsummiert) und Lizenzmuster. Alles seltene Ereignisse → kein Overhead.
	[HarmonyPatch]
	internal static class Patch_EnforceLicenseValues
	{
		internal static bool Suspended;

		private static IEnumerable<MethodBase> TargetMethods()
		{
			yield return AccessTools.Method(typeof(CareerManagerLicensesScreen), nameof(CareerManagerLicensesScreen.Activate));
			yield return AccessTools.Method(typeof(CareerManagerLicensePayingScreen), nameof(CareerManagerLicensePayingScreen.Activate));
			yield return AccessTools.Method(typeof(LicenseManager), nameof(LicenseManager.AcquireGeneralLicense), new[] { typeof(GeneralLicenseType_v2) });
			yield return AccessTools.Method(typeof(LicenseManager), nameof(LicenseManager.AcquireJobLicense), new[] { typeof(JobLicenseType_v2) });
			// Texte für Lizenzmuster/Info-Blatt (Preis, Copay, Zeitbonus) entstehen hier
			yield return AccessTools.Method(typeof(BookletCreator_Licenses), nameof(BookletCreator_Licenses.GetGeneralLicenseTemplateData));
			yield return AccessTools.Method(typeof(BookletCreator_Licenses), nameof(BookletCreator_Licenses.GetJobLicenseTemplateData));
		}

		[HarmonyPriority(Priority.Last)]
		private static void Prefix()
		{
			if (!Suspended)
				LicenseRules.Enforce();
		}
	}

	// =========================
	// PREIS IN DER LIZENZLISTE (Career Manager)
	// =========================
	// Beim Scrollen schreibt das Spiel jede Zeile neu ("$" + Preis, Format N2). Andere Mods überschreiben diesen
	// Text teils mit ihrem eigenen Preis (nur Anzeige – Kauf und Lizenzmuster nutzen den echten Wert). Für Lizenzen,
	// deren Preis CareerRework setzt, wird der Text danach wieder aus dem echten Preis geschrieben – exakt wie Vanilla.
	[HarmonyPatch]
	internal static class Patch_LicenseEntry_PriceText
	{
		private static FieldInfo? statusField;

		private static IEnumerable<MethodBase> TargetMethods()
		{
			var entry = AccessTools.Inner(typeof(CareerManagerLicensesScreen), "LicenseEntry");
			statusField = AccessTools.Field(entry, "status");
			yield return AccessTools.Method(entry, "UpdateGeneralLicenseData");
			yield return AccessTools.Method(entry, "UpdateJobLicenseData");
		}

		[HarmonyPriority(Priority.Last)]
		private static void Prefix(object[] __args)
		{
			if (__args.Length > 0 && __args[0] is ScriptableObject license)
				ExtraLicenses.ApplyOne(license, Main.E);
		}

		[HarmonyPriority(Priority.Last)]
		private static void Postfix(object __instance, object[] __args)
		{
			try
			{
				if (__args.Length == 0 || !(__args[0] is ScriptableObject license) || statusField == null)
					return;
				if (!LicenseRules.IsManaged(license) && !ExtraLicenses.ControlsPrice(license))
					return;

				var lm = LicenseManager.Instance;
				if (lm == null)
					return;
				bool owned = license is GeneralLicenseType_v2 g ? lm.IsGeneralLicenseAcquired(g)
					: license is JobLicenseType_v2 j && lm.IsJobLicenseAcquired(j);
				if (owned)
					return;

				if (statusField.GetValue(__instance) is TMPro.TMP_Text status)
					status.text = "$" + LicenseRules.GetPrice(license).ToString("N2", DV.Localization.LocalizationAPI.CC);
			}
			catch (Exception e)
			{
				Main.Log("License list price text: " + e.Message);
			}
		}
	}

	// =========================
	// KAUFBAR? (alle Voraussetzungen, auch zwei bzw. "eine der Starter-Loks")
	// =========================
	[HarmonyPatch(typeof(LicenseManager), nameof(LicenseManager.IsJobLicenseObtainable))]
	internal static class Patch_IsJobLicenseObtainable
	{
		private static void Postfix(LicenseManager __instance, JobLicenseType_v2 license, ref bool __result)
		{
			if (LicenseRules.TryGet(license, out var reqs))
				__result = !__instance.IsJobLicenseAcquired(license) && LicenseRules.AllMet(__instance, reqs);
		}
	}

	[HarmonyPatch(typeof(LicenseManager), nameof(LicenseManager.IsGeneralLicenseObtainable))]
	internal static class Patch_IsGeneralLicenseObtainable
	{
		private static void Postfix(LicenseManager __instance, GeneralLicenseType_v2 license, ref bool __result)
		{
			if (LicenseRules.TryGet(license, out var reqs))
				__result = !__instance.IsGeneralLicenseAcquired(license) && LicenseRules.AllMet(__instance, reqs);
		}
	}

	// =========================
	// CAREER MANAGER: "Lizenz fehlt" mit ALLEN fehlenden Voraussetzungen
	// =========================
	// Vanilla nennt nur eine Lizenz. Für unsere Lizenzen werden alle fehlenden genannt
	// (z. B. "Gleichzeitige Aufträge 1, Güterverkehr" oder "DE2 / DM3 / S060").
	[HarmonyPatch(typeof(CareerManagerLicensesScreen), nameof(CareerManagerLicensesScreen.HandleInputAction))]
	internal static class Patch_CareerManagerLicensesScreen_MissingText
	{
		private static FieldInfo? selectorField, entriesField;
		private static PropertyInfo? currentProp, jobSetProp, jobProp, generalSetProp, generalProp;

		private static bool Prefix(CareerManagerLicensesScreen __instance, InputAction input)
		{
			if (input != InputAction.Confirm || __instance == null)
				return true;

			try
			{
				selectorField ??= AccessTools.Field(typeof(ScrollableDisplayScreen), "selector");
				entriesField ??= AccessTools.Field(typeof(CareerManagerLicensesScreen), "licenseEntries");

				object? selector = selectorField?.GetValue(__instance);
				if (selector == null)
					return true;
				currentProp ??= AccessTools.Property(selector.GetType(), "Current");
				if (currentProp == null)
					return true;
				int index = (int)currentProp.GetValue(selector);

				if (!(entriesField?.GetValue(__instance) is IList entries) || index < 0 || index >= entries.Count)
					return true;

				object? entry = entries[index];
				if (entry == null)
					return true;

				var t = entry.GetType();
				jobSetProp ??= AccessTools.Property(t, "IsJobLicenseSet");
				jobProp ??= AccessTools.Property(t, "JobLicense");
				generalSetProp ??= AccessTools.Property(t, "IsGeneralLicenseSet");
				generalProp ??= AccessTools.Property(t, "GeneralLicense");

				ScriptableObject? license = null;
				if (jobSetProp != null && (bool)jobSetProp.GetValue(entry))
					license = jobProp?.GetValue(entry) as JobLicenseType_v2;
				else if (generalSetProp != null && (bool)generalSetProp.GetValue(entry))
					license = generalProp?.GetValue(entry) as GeneralLicenseType_v2;

				if (!LicenseRules.TryGet(license, out var reqs))
					return true;

				var lm = LicenseManager.Instance;
				if (lm == null)
					return true;

				bool acquired = license is JobLicenseType_v2 jl ? lm.IsJobLicenseAcquired(jl) : lm.IsGeneralLicenseAcquired((GeneralLicenseType_v2)license!);
				if (acquired)
					return true;

				var missing = reqs.Where(r => !r.IsMet(lm)).Select(r => r.Name()).ToList();
				if (missing.Count == 0)
					return true;		// kaufbar → Vanilla öffnet den Bezahl-Bildschirm

				__instance.infoScreen.SetInfoData(__instance, CareerManagerInfoScreen.Preset.MissingLicense, string.Join(", ", missing));
				__instance.screenSwitcher.SetActiveDisplay(__instance.infoScreen);
				return false;
			}
			catch (Exception e)
			{
				Main.Log("Missing-license text failed: " + e.Message);
				return true;
			}
		}
	}

	// =========================
	// LIZENZ-MUSTER: zweites Symbol bei "Voraussetzungen" (wie in DVMultiplayerIP)
	// =========================
	[HarmonyPatch(typeof(LicenseTemplatePaper), nameof(LicenseTemplatePaper.FillInData))]
	internal static class Patch_LicenseTemplatePaper_SecondRequirement
	{
		private const string ExtraName = "[CareerRework] RequiredLicenseIcon2";

		private static void Postfix(LicenseTemplatePaper __instance)
		{
			try
			{
				var icon = __instance.requiredLicenseIcon;
				if (icon == null)
					return;

				var parent = icon.transform.parent;
				var extraT = parent != null ? parent.Find(ExtraName) : null;

				// Welche Lizenz zeigt dieses Papier?
				ScriptableObject? license = null;
				for (var t = __instance.transform; t != null && license == null; t = t.parent)
				{
					var r = t.GetComponent<StaticLicenseBookletRender>();
					if (r != null)
						license = r.generalLicense != null ? r.generalLicense : (ScriptableObject?)r.jobLicense;
				}

				LicenseManager? lm = Main.WorldActive ? LicenseManager.Instance : null;
				Sprite? first = null, second = null;
				if (LicenseRules.TryGet(license, out var reqs) && reqs.Length >= 2)
				{
					first = LicenseRules.Icon(reqs[0].Display(lm));
					second = LicenseRules.Icon(reqs[1].Display(lm));
				}

				if (first == null || second == null)
				{
					if (extraT != null)
						extraT.gameObject.SetActive(false);
					return;
				}

				icon.gameObject.SetActive(true);
				icon.sprite = first;

				UnityEngine.UI.Image extra;
				if (extraT == null)
				{
					extra = UnityEngine.Object.Instantiate(icon, parent);
					extra.name = ExtraName;
				}
				else
				{
					extra = extraT.GetComponent<UnityEngine.UI.Image>();
					if (extra == null)
						return;
				}

				var rt = icon.rectTransform;
				var ert = extra.rectTransform;
				ert.anchorMin = rt.anchorMin;
				ert.anchorMax = rt.anchorMax;
				ert.pivot = rt.pivot;
				ert.sizeDelta = rt.sizeDelta;
				ert.localRotation = rt.localRotation;
				ert.localScale = rt.localScale;

				// sichtbare Breite (das Symbol behält sein Seitenverhältnis und ist schmaler als sein Rahmen)
				float vis = rt.rect.width;
				if (icon.preserveAspect && first.rect.height > 0f)
					vis = Mathf.Min(rt.rect.width, rt.rect.height * first.rect.width / first.rect.height);
				vis *= Mathf.Abs(rt.localScale.x);

				// zweites Symbol links daneben
				ert.anchoredPosition = rt.anchoredPosition - new Vector2(vis * 1.25f, 0f);
				extra.sprite = second;
				extra.gameObject.SetActive(true);
			}
			catch (Exception e)
			{
				Main.Log("License paper second icon failed: " + e.Message);
			}
		}
	}
}
