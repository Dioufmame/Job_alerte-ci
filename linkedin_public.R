#!/usr/bin/env Rscript
# ==========================================================================
# Offres data publiées sur LinkedIn — Côte d'Ivoire et sous-région
#
# Interroge la recherche d'emploi PUBLIQUE de LinkedIn (celle qu'on voit
# sur linkedin.com/jobs sans être connecté), pays par pays et mot-clé par
# mot-clé, puis envoie les nouvelles offres data sur Telegram.
#
# Aucune connexion à un compte LinkedIn : on ne lit que des pages publiques,
# lentement (une requête toutes les quelques secondes). LinkedIn peut
# néanmoins refuser certaines requêtes (HTTP 429) ou changer sa page : dans
# ce cas le script le signale dans les logs et passe à la suite, sans faire
# échouer le workflow. Voir README.md (section LinkedIn) pour les compromis.
# ==========================================================================

suppressPackageStartupMessages({
  library(rvest)
  library(xml2)
  library(httr)
  library(jsonlite)
  library(stringr)
  library(dplyr)
})

BROWSER_UA <- "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

# DRY_RUN=1 : affiche les offres dans les logs sans rien envoyer ni
# enregistrer (sert aux tests)
DRY_RUN <- Sys.getenv("DRY_RUN") %in% c("1", "true", "TRUE")

TELEGRAM_BOT_TOKEN <- Sys.getenv("TELEGRAM_BOT_TOKEN")
TELEGRAM_CHAT_ID   <- Sys.getenv("TELEGRAM_CHAT_ID")
if (!DRY_RUN && (TELEGRAM_BOT_TOKEN == "" || TELEGRAM_CHAT_ID == "")) {
  stop("TELEGRAM_BOT_TOKEN ou TELEGRAM_CHAT_ID manquant.")
}

# Mémoire partagée avec le relais des alertes mail LinkedIn
# (linkedin_relay.R) : une offre vue par l'un n'est pas renvoyée par l'autre.
SEEN_FILE <- "data/seen_linkedin_job_urls.json"

# --------------------------------------------------------------------------
# 1. CONFIGURATION
# --------------------------------------------------------------------------

# Pays recherchés. `lieu` = texte passé à LinkedIn ; `motif` = ce qu'on
# attend dans la localisation renvoyée (LinkedIn élargit parfois une
# recherche au monde entier quand il ne reconnaît pas un lieu : on écarte
# alors les offres hors zone).
PAYS <- list(
  list(nom = "Côte d'Ivoire", lieu = "Côte d'Ivoire", motif = "c[oô]te d.?ivoire|ivory coast|abidjan|bouak|yamoussoukro|san.?p[ée]dro"),
  list(nom = "Sénégal",       lieu = "Senegal",       motif = "s[ée]n[ée]gal|dakar|thi[èe]s"),
  list(nom = "Mali",          lieu = "Mali",          motif = "\\bmali\\b|bamako"),
  list(nom = "Burkina Faso",  lieu = "Burkina Faso",  motif = "burkina|ouagadougou|bobo"),
  list(nom = "Togo",          lieu = "Togo",          motif = "\\btogo\\b|lom[ée]"),
  list(nom = "Bénin",         lieu = "Benin",         motif = "b[ée]nin|cotonou|porto.?novo"),
  list(nom = "Niger",         lieu = "Niger",         motif = "\\bniger\\b|niamey"),
  list(nom = "Guinée",        lieu = "Guinea",        motif = "guin[ée]e?\\b|guinea\\b|conakry"),
  list(nom = "Ghana",         lieu = "Ghana",         motif = "ghana|accra|kumasi")
)
# Pour ajouter/retirer un pays sans toucher au code : secret ou variable
# LINKEDIN_PAYS, ex. "Côte d'Ivoire,Sénégal,Ghana" (noms de la liste ci-dessus)
pays_choisis <- str_trim(str_split(Sys.getenv("LINKEDIN_PAYS"), ",")[[1]])
pays_choisis <- pays_choisis[pays_choisis != ""]
if (length(pays_choisis) > 0) {
  PAYS <- Filter(function(p) p$nom %in% pays_choisis, PAYS)
}

# Recherches envoyées à LinkedIn (chacune est faite dans chaque pays).
# "data" ratisse déjà data analyst / scientist / engineer / manager...
RECHERCHES <- c(
  "data",
  "données",
  "business intelligence",
  "power bi",
  "statisticien",
  "suivi évaluation"
)

# Le titre de l'offre doit contenir au moins un de ces motifs (la recherche
# LinkedIn est floue et renvoie aussi des postes sans rapport)
TITRE_DATA <- paste(c(
  "\\bdata\\b", "donn[ée]es", "\\bbi\\b", "business intelligence",
  "power ?bi", "tableau", "d[ée]cisionnel", "analytics?", "analyste?",
  "analyst", "statisti", "machine learning", "\\bia\\b", "\\bai\\b",
  "intelligence artificielle", "\\bsql\\b", "python", "\\betl\\b",
  "reporting", "dashboard", "\\bmis\\b", "\\bkpi\\b", "pilotage",
  "performance", "contr[ôo]le de gestion", "suivi.{0,3}[ée]valuation",
  "\\bm&e\\b", "\\bmel\\b", "monitoring", "scientist", "engineer.{0,10}data",
  "big data", "data ?base", "base de donn[ée]es", "cartograph", "\\bsig\\b", "gis\\b"
), collapse = "|")

# Ancienneté maximale demandée à LinkedIn : r86400 = 24 h, r604800 = 7 jours
# 7 jours par défaut : si LinkedIn refuse une recherche à un passage (429),
# ses offres sont rattrapées aux passages suivants (les doublons sont
# filtrés par la mémoire des offres vues)
FENETRE <- Sys.getenv("LINKEDIN_FENETRE", "r604800")
# Pages de 10 offres lues par recherche (5 pages = 50 offres maximum)
PAGES_MAX <- 5
# Pause entre deux requêtes, en secondes (rester discret)
PAUSE <- 5
# Durée maximale de la collecte LinkedIn, en minutes. LinkedIn ralentit les
# serveurs GitHub (HTTP 429) : au-delà, on arrête et on envoie ce qu'on a.
# Les recherches sont faites dans un ordre différent à chaque passage, donc
# celles qui n'ont pas eu le temps passent en premier une prochaine fois.
TEMPS_MAX <- suppressWarnings(as.numeric(Sys.getenv("LINKEDIN_TEMPS_MAX", "15")))
if (is.na(TEMPS_MAX)) TEMPS_MAX <- 15
# Offres envoyées au maximum par passage (le reste part au passage suivant)
MAX_ENVOIS <- suppressWarnings(as.integer(Sys.getenv("LINKEDIN_MAX_ENVOIS", "80")))
if (is.na(MAX_ENVOIS)) MAX_ENVOIS <- 80
# Offres regroupées par message Telegram (évite une avalanche de messages)
PAR_MESSAGE <- 5

# --------------------------------------------------------------------------
# 2. FONCTIONS
# --------------------------------------------------------------------------

html_escape <- function(x) {
  x <- gsub("&", "&amp;", x, fixed = TRUE)
  x <- gsub("<", "&lt;", x, fixed = TRUE)
  gsub(">", "&gt;", x, fixed = TRUE)
}

# Une page de résultats publics LinkedIn. Renvoie un data.frame, vide si la
# page est vide (fin des résultats) ; NULL si LinkedIn a refusé.
lire_page <- function(mot, lieu, start) {
  url <- modify_url(
    "https://www.linkedin.com/jobs-guest/jobs/api/seeMoreJobPostings/search",
    query = list(keywords = mot, location = lieu, f_TPR = FENETRE, start = start)
  )
  for (essai in 1:2) {
    resp <- tryCatch(
      GET(url, add_headers(
        "User-Agent" = BROWSER_UA,
        "Accept" = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
        "Accept-Language" = "fr-FR,fr;q=0.9,en;q=0.8"
      ), timeout(30)),
      error = function(e) NULL
    )
    code <- if (is.null(resp)) NA else status_code(resp)
    if (!is.na(code) && code == 200) break
    if (!is.na(code) && code %in% c(400, 404)) return(data.frame())  # au-delà des derniers résultats
    resp <- NULL
    if (essai == 2) break
    message(sprintf("    LinkedIn a répondu %s, nouvelle tentative dans 30 s", code))
    Sys.sleep(30)
  }
  if (is.null(resp)) return(NULL)

  # Toute page inattendue (mur de connexion, page d'erreur...) est traitée
  # comme un refus plutôt que de faire planter le script
  tryCatch({
    txt <- content(resp, as = "text", encoding = "UTF-8")
    if (is.na(txt) || str_trim(txt) == "") return(data.frame())
    page  <- read_html(txt)
    # Document sans élément racine (page vide) : fin des résultats
    if (!inherits(page, "xml_node")) return(data.frame())
    cartes <- html_elements(page, "div.base-search-card, div.job-search-card")
    if (length(cartes) == 0) return(data.frame())

    texte <- function(nd, css) {
      v <- html_text2(html_element(nd, css))
      ifelse(is.na(v), "", str_squish(v))
    }
    urn  <- html_attr(cartes, "data-entity-urn")
    lien <- html_attr(html_element(cartes, "a.base-card__full-link, a"), "href")
    id   <- str_match(urn, "jobPosting:(\\d+)")[, 2]
    id   <- ifelse(is.na(id), str_match(lien, "-(\\d+)(\\?|/|$)")[, 2], id)

    data.frame(
      id         = id,
      titre      = texte(cartes, ".base-search-card__title"),
      entreprise = texte(cartes, ".base-search-card__subtitle"),
      lieu       = texte(cartes, ".job-search-card__location"),
      date       = html_attr(html_element(cartes, "time"), "datetime"),
      stringsAsFactors = FALSE
    ) %>% filter(!is.na(id), titre != "")
  }, error = function(e) {
    message("    Page LinkedIn illisible : ", conditionMessage(e))
    NULL
  })
}

url_offre <- function(id) sprintf("https://www.linkedin.com/jobs/view/%s/", id)

load_seen <- function() {
  if (!file.exists(SEEN_FILE)) return(character(0))
  tryCatch(as.character(unlist(fromJSON(SEEN_FILE))), error = function(e) character(0))
}

save_seen <- function(x) {
  x <- tail(unique(x), 5000)
  dir.create(dirname(SEEN_FILE), showWarnings = FALSE, recursive = TRUE)
  write(toJSON(x, auto_unbox = FALSE), SEEN_FILE)
}

send_telegram <- function(text) {
  if (DRY_RUN) { message("[DRY_RUN] message non envoyé :\n", text); return(invisible(TRUE)) }
  res <- POST(
    sprintf("https://api.telegram.org/bot%s/sendMessage", TELEGRAM_BOT_TOKEN),
    body = list(chat_id = TELEGRAM_CHAT_ID, text = text, parse_mode = "HTML",
                disable_web_page_preview = "true"),
    encode = "form"
  )
  if (status_code(res) == 429) {  # Telegram demande de ralentir
    Sys.sleep(20)
    return(send_telegram(text))
  }
  if (status_code(res) != 200) {
    message("Erreur envoi Telegram: ", content(res, "text", encoding = "UTF-8"))
  }
  invisible(status_code(res) == 200)
}

# --------------------------------------------------------------------------
# 3. EXÉCUTION
# --------------------------------------------------------------------------

resultats <- list()
n_refus <- 0
n_requetes <- 0
debut <- Sys.time()
combinaisons <- expand.grid(i_pays = seq_along(PAYS), mot = RECHERCHES, stringsAsFactors = FALSE)
combinaisons <- combinaisons[sample(nrow(combinaisons)), ]
n_faites <- 0
for (r in seq_len(nrow(combinaisons))) {
  if (as.numeric(difftime(Sys.time(), debut, units = "mins")) > TEMPS_MAX) {
    message(sprintf("Temps maximum atteint (%s min) : %d recherche(s) sur %d faites ce passage.", TEMPS_MAX, n_faites, nrow(combinaisons)))
    break
  }
  p   <- PAYS[[combinaisons$i_pays[r]]]
  mot <- combinaisons$mot[r]
  n_faites <- n_faites + 1
  n_page <- 0
  for (k in seq_len(PAGES_MAX)) {
    n_requetes <- n_requetes + 1
    df <- lire_page(mot, p$lieu, (k - 1) * 10)
    Sys.sleep(PAUSE)
    if (is.null(df)) { n_refus <- n_refus + 1; break }
    if (nrow(df) == 0) break
    df$pays <- p$nom
    df$motif_pays <- p$motif
    resultats[[length(resultats) + 1]] <- df
    n_page <- n_page + nrow(df)
    if (nrow(df) < 10) break
  }
  message(sprintf("LinkedIn %-14s « %s » : %d offre(s)", p$nom, mot, n_page))
}

offres <- bind_rows(resultats)
message(sprintf("%d requête(s), %d refusée(s) par LinkedIn, %d offre(s) brutes.", n_requetes, n_refus, nrow(offres)))
if (n_requetes > 0 && n_refus == n_requetes) {
  message("::warning::LinkedIn a refusé toutes les requêtes ce passage-ci (blocage temporaire probable).")
}
if (nrow(offres) == 0) quit(save = "no", status = 0)

offres <- offres %>%
  distinct(id, .keep_all = TRUE) %>%
  filter(str_detect(str_to_lower(lieu), motif_pays))
ecartees <- offres %>% filter(!str_detect(str_to_lower(titre), TITRE_DATA))
if (nrow(ecartees) > 0) {
  # Pour ajuster TITRE_DATA si une offre utile passe à la trappe
  message("Titres écartés (pas de mot-clé data) : ", paste(head(ecartees$titre, 60), collapse = " | "))
}
offres <- offres %>%
  filter(str_detect(str_to_lower(titre), TITRE_DATA))
message(sprintf("%d offre(s) data dans la zone.", nrow(offres)))

seen <- load_seen()
nouvelles <- offres %>%
  mutate(url = url_offre(id)) %>%
  filter(!url %in% seen) %>%
  arrange(desc(date))
message(sprintf("%d nouvelle(s) offre(s).", nrow(nouvelles)))
if (nrow(nouvelles) == 0) quit(save = "no", status = 0)

a_envoyer <- head(nouvelles, MAX_ENVOIS)
if (nrow(nouvelles) > MAX_ENVOIS) {
  message(sprintf("%d offre(s) gardée(s) pour le passage suivant.", nrow(nouvelles) - MAX_ENVOIS))
}

lots <- split(seq_len(nrow(a_envoyer)), ceiling(seq_len(nrow(a_envoyer)) / PAR_MESSAGE))
for (lot in lots) {
  blocs <- vapply(lot, function(i) {
    o <- a_envoyer[i, ]
    sprintf("📌 <b>%s</b>\n🏢 %s\n📍 %s%s\n🔗 %s",
            html_escape(o$titre), html_escape(o$entreprise), html_escape(o$lieu),
            ifelse(is.na(o$date), "", paste0(" · publiée le ", format(as.Date(o$date), "%d/%m"))),
            o$url)
  }, character(1))
  send_telegram(paste0("💼 <b>Offres data LinkedIn</b>\n\n", paste(blocs, collapse = "\n\n")))
  Sys.sleep(2)
}

if (!DRY_RUN) save_seen(c(seen, a_envoyer$url))
message(sprintf("Terminé : %d offre(s) LinkedIn envoyée(s) en %d message(s).", nrow(a_envoyer), length(lots)))
