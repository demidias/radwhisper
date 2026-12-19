import Foundation
@testable import RadWhisperCore

// Vérifications du cœur, sans framework de test (les outils en ligne de
// commande de macOS, sans Xcode, ne fournissent pas les macros de Swift Testing).
//   swift run rw-checks

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var current = ""

func expect(_ cond: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
            file: StaticString = #fileID, line: UInt = #line) {
    let ok = (try? cond()) ?? false
    if !ok {
        failures += 1
        let m = message()
        print("  ✘ \(current) — \(file):\(line)\(m.isEmpty ? "" : " — " + m)")
    }
}

struct RequireError: Error {}

func require<T>(_ v: T?, file: StaticString = #fileID, line: UInt = #line) throws -> T {
    guard let v else {
        expect(false, file: file, line: line)
        throw RequireError()
    }
    return v
}

func expectThrows<E: Error>(_ type: E.Type, file: StaticString = #fileID, line: UInt = #line, _ body: () throws -> Void) {
    do {
        try body()
        expect(false, file: file, line: line)
    } catch is E {
    } catch {
        expect(false, file: file, line: line)
    }
}

func fail(_ msg: String, file: StaticString = #fileID, line: UInt = #line) {
    print("  ✘ \(msg)")
    expect(false, file: file, line: line)
}

nonisolated(unsafe) var count = 0
func run(_ name: String, _ body: () throws -> Void) {
    current = name
    count += 1
    let before = failures
    do { try body() } catch { failures += 1; print("  ✘ \(name) — exception \(error)") }
    print(failures == before ? "✔ \(name)" : "✘ \(name)")
}

func runAll() {
    run("CloudTests.decoupageGeneration") { CloudTests().decoupageGeneration() }
    run("CloudTests.gardeFousFaits") { CloudTests().gardeFousFaits() }
    run("CloudTests.reglages") { try CloudTests().reglages() }
    run("CloudTests.consignes") { CloudTests().consignes() }
    run("Speller.accentsEtDoublesLettres") { SpellerTests().accentsEtDoublesLettres() }
    run("Speller.uneLettreSurLesMotsLongs") { SpellerTests().uneLettreSurLesMotsLongs() }
    run("Speller.pasDeFaussesCorrections") { SpellerTests().pasDeFaussesCorrections() }
    run("Speller.dansLaChaine") { SpellerTests().dansLaChaine() }
    run("Speller.fichier") { SpellerTests().fichier() }
    run("Bench.erreursGraves") { BenchTests().erreursGraves() }
    run("Bench.choixDuBanc") { BenchTests().choixDuBanc() }
    run("Targeted.motsRates") { TargetedTests().motsRates() }
    run("Targeted.classement") { TargetedTests().classement() }
    run("Targeted.syntheseStockage") { try TargetedTests().syntheseStockage() }
    run("Homophones.corrige") { HomophoneTests().corrige() }
    run("Homophones.neTouchePasAuTexteCorrect") { HomophoneTests().neTouchePasAuTexteCorrect() }
    run("Homophones.dansLaChaine") { HomophoneTests().dansLaChaine() }
    run("Import.retrouveLePassage") { ImportTests().retrouveLePassage() }
    run("Import.archive") { try ImportTests().archive() }
    run("Import.decoupeLongEnregistrement") { ImportTests().decoupeLongEnregistrement() }
    run("Stream.coupureALaPause") { try StreamTests().coupureALaPause() }
    run("Stream.pasDeCoupureSansPauseLongue") { StreamTests().pasDeCoupureSansPauseLongue() }
    run("Stream.coupureForcee") { try StreamTests().coupureForcee() }
    run("Stream.detectionDeParole") { StreamTests().detectionDeParole() }
    run("Stream.amorce") { StreamTests().amorce() }
    run("DecodeBudget.budget") { DecodeBudgetTests().budget() }
    run("DecodeBudget.decoupageLectureLongue") { DecodeBudgetTests().decoupageLectureLongue() }
    run("DecodeBudget.coupureAuCalme") { DecodeBudgetTests().coupureAuCalme() }
    run("Audio.fftAllerRetour") { AudioTests().fftAllerRetour() }
    run("Audio.passeHaut") { AudioTests().passeHaut() }
    run("Audio.reductionBruit") { AudioTests().reductionBruit() }
    run("Audio.casLimites") { AudioTests().casLimites() }
    run("Audio.normalisation") { AudioTests().normalisation() }
    run("Audio.reglagesAudio") { try AudioTests().reglagesAudio() }
    run("CloudContext.consignesPersonnelles") { CloudContextTests().consignesPersonnelles() }
    run("CloudContext.choixModeles") { CloudContextTests().choixModeles() }
    run("CloudContext.consignesSysteme") { CloudContextTests().consignesSysteme() }
    run("CloudContext.lexiqueTermes") { try CloudContextTests().lexiqueTermes() }
    run("CloudContext.reglagesPersonnalisation") { try CloudContextTests().reglagesPersonnalisation() }
    run("TrainingTests.formeDitePonctuation") { TrainingTests().formeDitePonctuation() }
    run("TrainingTests.formeDiteAllerRetour") { TrainingTests().formeDiteAllerRetour() }
    run("TrainingTests.formeDiteNaturelle") { TrainingTests().formeDiteNaturelle() }
    run("TrainingTests.decoupage") { TrainingTests().decoupage() }
    run("TrainingTests.tauxErreur") { TrainingTests().tauxErreur() }
    run("TrainingTests.correctionsDetectees") { TrainingTests().correctionsDetectees() }
    run("TrainingTests.wav") { TrainingTests().wav() }
    run("TrainingTests.typeDevine") { TrainingTests().typeDevine() }
    run("TrainingTests.stockage") { try TrainingTests().stockage() }
    run("CommandTests.virguleEtPoint") { CommandTests().virguleEtPoint() }
    run("CommandTests.absorbeLaPonctuationDeWhisper") { CommandTests().absorbeLaPonctuationDeWhisper() }
    run("CommandTests.aLaLigneEtParagraphe") { CommandTests().aLaLigneEtParagraphe() }
    run("CommandTests.pointVirguleEtInterrogation") { CommandTests().pointVirguleEtInterrogation() }
    run("CommandTests.pointNomCommunConserve") { CommandTests().pointNomCommunConserve() }
    run("CommandTests.parenthesesEtGuillemets") { CommandTests().parenthesesEtGuillemets() }
    run("CommandTests.tiretEnPuce") { CommandTests().tiretEnPuce() }
    run("CommandTests.ponctuationAutoConserveeSansCommande") { CommandTests().ponctuationAutoConserveeSansCommande() }
    run("CommandTests.ponctuationAutoSupprimeeAvecCommande") { CommandTests().ponctuationAutoSupprimeeAvecCommande() }
    run("CommandTests.decimalesProtegees") { CommandTests().decimalesProtegees() }
    run("CommandTests.commandesDesactivees") { CommandTests().commandesDesactivees() }
    run("CommandTests.espaceFineOuNormale") { CommandTests().espaceFineOuNormale() }
    run("CleanupTests.hesitations") { CleanupTests().hesitations() }
    run("CleanupTests.millimetresNeSontPasDesHesitations") { CleanupTests().millimetresNeSontPasDesHesitations() }
    run("CleanupTests.hallucinations") { CleanupTests().hallucinations() }
    run("LexiconTests.regexStylePythonEtChiffresProteges") { LexiconTests().regexStylePythonEtChiffresProteges() }
    run("LexiconTests.enteteDeuxPointsMalTranscrit") { LexiconTests().enteteDeuxPointsMalTranscrit() }
    run("LexiconTests.remplacements") { LexiconTests().remplacements() }
    run("LexiconTests.casseDesAcronymes") { LexiconTests().casseDesAcronymes() }
    run("LexiconTests.promptWhisper") { LexiconTests().promptWhisper() }
    run("LexiconTests.chargementJSON") { try LexiconTests().chargementJSON() }
    run("CursorTests.debutDeChamp") { CursorTests().debutDeChamp() }
    run("CursorTests.milieuDePhrase") { CursorTests().milieuDePhrase() }
    run("CursorTests.apresFinDePhrase") { CursorTests().apresFinDePhrase() }
    run("CursorTests.acronymeProtege") { CursorTests().acronymeProtege() }
    run("CursorTests.ponctuationEnTete") { CursorTests().ponctuationEnTete() }
    run("CursorTests.champSelectionne") { CursorTests().champSelectionne() }
    run("MacroTests.chargement") { MacroTests().chargement() }
    for p in MacroTests.phrases { run("MacroTests.declenchement(\(p))") { MacroTests().declenchement(phrase: p) } }
    run("MacroTests.modeleInconnu") { MacroTests().modeleInconnu() }
    run("MacroTests.dicteeOrdinaire") { MacroTests().dicteeOrdinaire() }
    run("MacroTests.aliasEnTete") { MacroTests().aliasEnTete() }
    run("FieldTests.suivantEtBouclage") { try FieldTests().suivantEtBouclage() }
    run("FieldTests.precedent") { FieldTests().precedent() }
    run("FieldTests.limiteAuModeleInsere") { FieldTests().limiteAuModeleInsere() }
    run("FieldTests.positionsUTF16") { FieldTests().positionsUTF16() }
    run("GuardTests.accepteNettoyage") { GuardTests().accepteNettoyage() }
    run("GuardTests.rejetteChiffre") { GuardTests().rejetteChiffre() }
    run("GuardTests.rejetteLateralite") { GuardTests().rejetteLateralite() }
    run("GuardTests.rejetteNegation") { GuardTests().rejetteNegation() }
    run("GuardTests.rejetteAjout") { GuardTests().rejetteAjout() }
    run("GuardTests.nettoyageSortie") { GuardTests().nettoyageSortie() }
    run("SettingsTests.fichierParDefaut") { try SettingsTests().fichierParDefaut() }
    run("SettingsTests.clesManquantesEtProfils") { try SettingsTests().clesManquantesEtProfils() }
    run("SettingsTests.erreurLisible") { SettingsTests().erreurLisible() }
    run("SettingsTests.historique") { SettingsTests().historique() }
}

runAll()
print(failures == 0 ? "\n✔ \(count) vérifications réussies" : "\n✘ \(failures) échec(s) sur \(count)")
exit(failures == 0 ? 0 : 1)
