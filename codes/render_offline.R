# Render a Quarto revealjs .qmd into a normal ("online") HTML and a fully
# self-contained ("offline") HTML that needs neither internet nor any
# companion file (fonts/css/js/images/videos all inlined as data URIs /
# <style> / <script>).
#
# Before rendering, `renderDual()` checks the .qmd for any local image links
# (`![](...)`), publishes them to `S:/figure` (served at
# https://drhuyue.site:10002/sammo3182/figure/<file>) under a project prefix,
# and relinks them in the .qmd. Figures already on a URL are left alone.
#
# Works on any revealjs .qmd unmodified -- it does not rely on any
# project-specific params or helper functions inside the .qmd. Quarto's own
# `embed-resources: true` inlines most local assets, but empirically still
# leaves the revealjs core/plugin JS+CSS, `{{< video >}}` shortcode sources
# (e.g. `{{< video https://.../clip.mp4 >}}`), and any remote-hosted
# image/css (e.g. a title-slide background image hosted elsewhere) as
# separate <script src>/<link href>/<source src> references into the
# "<name>_files/" folder or a remote URL. This script does a second pass
# over the rendered HTML and inlines *everything* still referenced that
# way, local or remote, so the offline file has zero external dependencies.
#
# Usage (from repo root, in R/Positron):
#   source("codes/render_offline.R")
#   renderDual("slides/conference/organizedParticipation.qmd")
#   publishFigures("slides/guestLecture/language_book_cn.qmd", prefix = "languageBook")

library(pacman)
p_load(fs, stringr, readr, purrr, base64enc, cli, dplyr, tibble)

# Prompt wrapper: lower-cased answer, "" when non-interactive
.askLower <- \(msg) str_to_lower(readline(msg))

# Local image files referenced by `![](...)` tags in a qmd (remote URLs and
# data URIs are ignored; links whose file is missing are reported and dropped).
.findLocalFigures <- function(
  qmd_file,
  regex_image = "\\.(png|jpe?g|gif|svg|pdf)$"
) {
  dir_qmd <- path_dir(path_abs(qmd_file))

  link_all <- str_match_all(
    paste(read_lines(qmd_file), collapse = "\n"),
    "!\\[[^\\]]*\\]\\(\\s*([^)\\s]+)"
  )[[1L]][, 2L] |>
    unique() |>
    str_remove("^\\./")

  # Keep relative paths to image files only (drop http(s)://, data:, //host)
  link_local <- link_all[
    !str_detect(link_all, "^([a-zA-Z][a-zA-Z0-9+.-]*:|//)") &
      str_detect(str_to_lower(link_all), regex_image)
  ]

  file_local <- path_norm(path(dir_qmd, link_local))
  is_missing <- !file_exists(file_local)
  if (any(is_missing)) {
    cli_alert_warning("Referenced but not found, skipped:")
    walk(link_local[is_missing], cli_li)
  }
  unique(file_local[!is_missing])
}

# Rewrite each image tag that points at a published local file to
# ![<caption>](<url>){<attrs>}. Existing captions and {...} attributes are kept
# (heights are tuned per slide); `attr_default` is added only when a tag has none.
.relinkQmd <- function(
  qmd_file,
  file_plot,
  url_new,
  attr_default = '{fig-align="center" height=600}'
) {
  text_old <- read_lines(qmd_file)

  # Links as written in the qmd, relative to its folder (e.g. images/x/a.svg)
  link_old <- path_rel(file_plot, start = path_dir(path_abs(qmd_file))) |>
    as.character()

  url_lookup <- set_names(url_new, link_old)
  link_escaped <- str_replace_all(link_old, "[[:punct:]]", "\\\\\\0")
  combined_pattern <- str_c(
    "!\\[([^\\]]*)\\]\\(\\s*(?:\\./)?(",
    str_c(link_escaped, collapse = "|"),
    ")\\s*\\)(\\{[^}]*\\})?"
  )
  text_new <- str_replace_all(text_old, combined_pattern, function(m) {
    parts <- str_match(m, combined_pattern)
    attr_use <- if_else(is.na(parts[, 4L]), attr_default, parts[, 4L])
    str_c("![", parts[, 2L], "](", url_lookup[parts[, 3L]], ")", attr_use)
  })

  n_changed <- sum(text_new != text_old)
  if (n_changed > 0) {
    write_lines(text_new, qmd_file)
    cli_alert_success("Updated {n_changed} line(s) in {path_file(qmd_file)}")
  }
  invisible(n_changed)
}

# Copy `file_plot` to `dir_target` under `prefix`, optionally delete the local
# copies, then relink the qmd. Returns a tibble of what happened.
.publishFiles <- function(
  file_plot,
  prefix,
  dir_target,
  qmd_file,
  url_base = "https://drhuyue.site:10002/sammo3182/figure/"
) {
  prefix <- str_c(str_remove(prefix, "_$"), "_")

  file_name <- path_file(file_plot)
  name_new <- if_else(
    str_starts(file_name, fixed(prefix)),
    file_name,
    str_c(prefix, file_name)
  )
  if (anyDuplicated(name_new) > 0) {
    cli_abort(
      "Different sources would be published under the same name: {unique(name_new[duplicated(name_new)])}"
    )
  }
  path_dest <- path(dir_target, name_new)

  # Per-file decision; existing files are overwritten unless the user skips
  action <- rep("copy", length(path_dest)) |> set_names(path_dest)
  path_exist <- path_dest[file_exists(path_dest)]

  if (length(path_exist) > 0) {
    cli_alert_warning("These files already exist in {dir_target}:")
    walk(path_exist, \(f) cli_li(path_file(f)))

    choice <- .askLower(
      "Overwrite (o), skip (s), or decide file-by-file (d)? [o/s/d]: "
    )
    if (choice == "s") {
      action[path_exist] <- "skip"
    } else if (choice == "d") {
      answer_each <- map_chr(path_exist, \(f) {
        .askLower(
          str_glue("  {path_file(f)} - overwrite (o) or skip (s)? [o/s]: ")
        )
      })
      action[path_exist] <- if_else(answer_each == "s", "skip", "copy")
    }
  }

  is_copy <- action == "copy"
  dir_create(dir_target)
  file_copy(file_plot[is_copy], path_dest[is_copy], overwrite = TRUE)

  cli_alert_success("Copied {sum(is_copy)} file(s) to {dir_target}")
  if (any(!is_copy)) {
    cli_alert_info("Skipped {sum(!is_copy)} file(s) already present")
  }

  if (any(is_copy)) {
    if (.askLower("Delete the local copies that were published? [y/N]: ") == "y") {
      file_delete(file_plot[is_copy])
      cli_alert_success("Deleted {sum(is_copy)} local file(s)")
    } else {
      cli_alert_info("Local copies kept")
    }
  }

  url_new <- str_c(url_base, name_new)
  .relinkQmd(qmd_file, file_plot, url_new)

  tibble(
    source = file_plot,
    published = path_dest,
    url = url_new,
    action = action
  )
}

#' Publish local images referenced in a .qmd to `dir_target` and relink them
#'
#' @param qmd_file path to the .qmd file (prompted interactively if omitted)
#' @param prefix filename prefix prepended to each published figure (defaults
#'   to the .qmd file stem)
#' @param dir_target destination directory served at `url_base`
#' @param url_base base URL corresponding to `dir_target`
publishFigures <- function(
  qmd_file = NULL,
  prefix = NULL,
  dir_target = "S:/figure",
  url_base = "https://drhuyue.site:10002/sammo3182/figure/"
) {
  if (is.null(qmd_file) || !file_exists(qmd_file)) {
    qmd_file <- readline("Path to the .qmd file: ")
  }
  if (!file_exists(qmd_file)) {
    cli_abort("File not found: {qmd_file}")
  }

  file_plot <- .findLocalFigures(qmd_file)
  if (length(file_plot) == 0) {
    cli_alert_info("No unpublished local figures in {path_file(qmd_file)}")
    return(invisible(NULL))
  }
  cli_alert_info(
    "{length(file_plot)} local figure(s) in {path_file(qmd_file)} not yet published:"
  )
  walk(path_rel(file_plot, start = path_dir(path_abs(qmd_file))), cli_li)

  if (is.null(prefix) || prefix == "") {
    prefix_default <- path_ext_remove(path_file(qmd_file))
    prefix <- readline(
      str_glue("Prefix to prepend to each filename [{prefix_default}]: ")
    )
    if (prefix == "") prefix <- prefix_default
  }

  .publishFiles(file_plot, prefix, dir_target, qmd_file, url_base = url_base)
}

.mimeFromExt <- function(ext) {
  switch(
    tolower(ext),
    png = "image/png",
    jpg = ,
    jpeg = "image/jpeg",
    gif = "image/gif",
    svg = "image/svg+xml",
    webp = "image/webp",
    mp4 = "video/mp4",
    webm = "video/webm",
    ogg = ,
    ogv = "video/ogg",
    mov = "video/quicktime",
    "application/octet-stream"
  )
}

.isRemote <- function(url) grepl("^https?://", url)

.withLongTimeout <- function(expr) {
  old <- options(timeout = max(600, getOption("timeout")))
  on.exit(options(old), add = TRUE)
  expr
}

# Persistent cache for remote resources, so a URL fetched once successfully is
# never re-requested (avoids GitLab's per-IP 429 rate limit, which hits hard
# because nearly every deck pulls the same logo).
.remoteCacheDir <- function() {
  d <- tools::R_user_dir("render_offline", which = "cache")
  dir.create(d, recursive = TRUE, showWarnings = FALSE)
  d
}

.remoteCachePath <- function(url) {
  url_file <- tempfile()
  writeLines(url, url_file)
  url_hash <- unname(tools::md5sum(url_file))
  unlink(url_file)
  key <- paste0(
    substr(url_hash, 1, 12),
    "_",
    substr(gsub("[^A-Za-z0-9._-]", "_", basename(sub("[?#].*$", "", url))), 1, 80)
  )
  file.path(.remoteCacheDir(), key)
}

# Download a remote URL into the cache (with a browser-like User-Agent, which
# Wikimedia requires, and retries with backoff for 429/5xx) and return the
# cached file path.
.fetchRemote <- function(url, tries = 3) {
  cached <- .remoteCachePath(url)
  if (file.exists(cached) && file.info(cached)$size > 0) {
    return(cached)
  }
  ua <- "Mozilla/5.0 (Windows NT 10.0; Win64; x64) render_offline.R"
  tmp <- tempfile()
  on.exit(unlink(tmp))
  for (i in seq_len(tries)) {
    ok <- tryCatch(
      {
        .withLongTimeout(utils::download.file(
          url, tmp,
          mode = "wb", quiet = TRUE, method = "libcurl",
          headers = c("User-Agent" = ua)
        ))
        TRUE
      },
      error = \(e) FALSE,
      warning = \(w) FALSE
    )
    if (ok && file.exists(tmp) && file.info(tmp)$size > 0) {
      file.copy(tmp, cached, overwrite = TRUE)
      return(cached)
    }
    if (i < tries) Sys.sleep(5 * i)
  }
  stop("Failed to download after ", tries, " tries: ", url)
}

.readBinResource <- function(url, base_dir) {
  if (.isRemote(url)) {
    path <- .fetchRemote(url)
    readBin(path, "raw", file.size(path))
  } else {
    path <- file.path(base_dir, utils::URLdecode(url))
    readBin(path, "raw", file.info(path)$size)
  }
}

.readTextResource <- function(url, base_dir) {
  if (.isRemote(url)) {
    readr::read_file(.fetchRemote(url))
  } else {
    readr::read_file(file.path(base_dir, utils::URLdecode(url)))
  }
}

# a resource reference worth inlining: not already a data: URI, and either a
# remote http(s) URL or a local relative path (never an absolute path/anchor)
.isInlinable <- function(url) {
  !startsWith(url, "data:") &&
    !startsWith(url, "#") &&
    !startsWith(url, "mailto:") &&
    (.isRemote(url) || !grepl("^([a-zA-Z]:)?/", url))
}

.inlineOneCss <- function(m, base_dir) {
  url <- stringr::str_match(m, 'href="([^"]+)"')[, 2]
  if (!.isInlinable(url)) {
    return(m)
  }
  css <- tryCatch(.readTextResource(url, base_dir), error = \(e) NA)
  if (is.na(css)) {
    warning("Could not inline stylesheet, left as-is: ", url)
    return(m)
  }
  paste0("<style>\n", css, "\n</style>")
}

.inlineOneScript <- function(m, base_dir) {
  url <- stringr::str_match(m, 'src="([^"]+)"')[, 2]
  if (!.isInlinable(url)) {
    return(m)
  }
  js <- tryCatch(.readTextResource(url, base_dir), error = \(e) NA)
  if (is.na(js)) {
    warning("Could not inline script, left as-is: ", url)
    return(m)
  }
  paste0("<script>\n", js, "\n</script>")
}

.inlineOneBinary <- function(m, attr, base_dir) {
  url <- stringr::str_match(m, paste0(attr, '="([^"]+)"'))[, 2]
  if (!.isInlinable(url)) {
    return(m)
  }
  ext <- tools::file_ext(sub("[?#].*$", "", url))
  bin <- tryCatch(.readBinResource(url, base_dir), error = \(e) NULL)
  if (is.null(bin)) {
    warning("Could not inline resource, left as-is: ", url)
    return(m)
  }
  uri <- paste0(
    "data:",
    .mimeFromExt(ext),
    ";base64,",
    base64enc::base64encode(bin)
  )
  paste0(attr, '="', uri, '"')
}

# inline every stylesheet link, script tag, image reference (src /
# data-src / data-background-image / href), and <video><source src="..."></>
# (e.g. from a `{{< video >}}` shortcode) that isn't already a data: URI --
# whether it points at a remote URL or a local relative path/folder.
.inlineAllResources <- function(html, base_dir) {
  css_pattern <- '<link(?=[^>]*\\brel="stylesheet")(?=[^>]*\\bhref="[^"]+")[^>]*>'
  html <- stringr::str_replace_all(html, css_pattern, \(m) {
    purrr::map_chr(m, .inlineOneCss, base_dir = base_dir)
  })

  script_pattern <- '<script(?=[^>]*\\bsrc="[^"]+")[^>]*></script>'
  html <- stringr::str_replace_all(html, script_pattern, \(m) {
    purrr::map_chr(m, .inlineOneScript, base_dir = base_dir)
  })

  media_ext <- "png|jpe?g|gif|svg|webp|mp4|webm|og[gv]|mov"
  # One combined-pattern pass over all four attrs instead of four reduce passes.
  media_pattern <- paste0(
    "(?:src|data-src|data-background-image|href)=\"[^\"]+\\.(?:",
    media_ext,
    ")(?:[?#][^\"]*)?\""
  )
  html <- stringr::str_replace_all(
    html,
    stringr::regex(media_pattern, ignore_case = TRUE),
    \(m) {
      purrr::map_chr(
        m,
        \(match) .inlineOneBinary(
          match,
          attr = sub('=.*', '', match),
          base_dir = base_dir
        )
      )
    }
  )

  html
}

# recursively copy a directory's contents into `to` (created if needed),
# overwriting anything already there -- base R has no direct equivalent
.copyDirContents <- function(from, to) {
  rel <- list.files(from, recursive = TRUE)
  if (length(rel) == 0) {
    return(invisible())
  }
  dest <- file.path(to, rel)
  for (d in unique(dirname(dest))) {
    dir.create(d, recursive = TRUE, showWarnings = FALSE)
  }
  file.copy(file.path(from, rel), dest, overwrite = TRUE)
}

.ensureGitignored <- function(repo_root, pattern) {
  gi <- file.path(repo_root, ".gitignore")
  lines <- if (file.exists(gi)) readLines(gi, warn = FALSE) else character()
  if (!pattern %in% lines) {
    writeLines(c(lines, pattern), gi)
    message("Added '", pattern, "' to .gitignore")
  }
}

# walk upward from `path` looking for a .Rproj file or a .git folder
.findRepoRoot <- function(path) {
  dir <- normalizePath(dirname(path))
  repeat {
    if (
      length(Sys.glob(file.path(dir, "*.Rproj"))) > 0 ||
        dir.exists(file.path(dir, ".git"))
    ) {
      return(dir)
    }
    parent <- dirname(dir)
    if (parent == dir) {
      stop("Could not find repo root (.Rproj or .git) above ", path)
    }
    dir <- parent
  }
}

#' Render both the online and offline HTML for a revealjs .qmd
#'
#' @param qmd_path path to the .qmd file
#' @param seafile_dir destination to move the offline HTML to (overwritten
#'   if a file with the same name already exists there); the file no longer
#'   exists in the repo afterward
#' @param repo_root repo root, used to locate/update .gitignore
#' @param keep_offline_files keep the "<name>_files/" support folder (the
#'   one quarto produces for the document, reused by both the online and
#'   offline renders) instead of deleting it once inlined. Defaults to TRUE
#'   because the *online* HTML (which stays in the repo) references this
#'   folder by relative path rather than embedding it -- deleting it breaks
#'   the online render (e.g. reveal.js plugin scripts like the speaker-notes
#'   timer 404 and silently fail to load). Only pass FALSE if you don't care
#'   about the online HTML working, or will regenerate the folder before
#'   using it.
#' @param publish_figures if TRUE (default), check the .qmd for local image
#'   links and publish/relink them via `publishFigures()` before rendering
#' @param figure_prefix optional prefix forwarded to `publishFigures()`
#'   (defaults to prompting interactively or using the .qmd stem)
#' @param figure_dir target directory forwarded to `publishFigures()`
renderDual <- function(
  qmd_path,
  seafile_dir = "D:/Seafile/WW_share",
  repo_root = .findRepoRoot(qmd_path),
  keep_offline_files = TRUE,
  publish_figures = TRUE,
  figure_prefix = NULL,
  figure_dir = "S:/figure"
) {
  qmd_path <- normalizePath(qmd_path, mustWork = TRUE)

  published_figures <- NULL
  if (isTRUE(publish_figures)) {
    published_figures <- publishFigures(
      qmd_file = qmd_path,
      prefix = figure_prefix,
      dir_target = figure_dir
    )
    # Drop any cached remote copy for newly uploaded/overwritten figures
    if (!is.null(published_figures)) {
      url_copied <- published_figures$url[published_figures$action == "copy"]
      walk(url_copied, function(u) {
        cached <- .remoteCachePath(u)
        if (file.exists(cached)) unlink(cached)
      })
    }
  }

  dir <- dirname(qmd_path)
  base <- tools::file_path_sans_ext(basename(qmd_path))

  online_html <- file.path(dir, paste0(base, ".html"))
  offline_html <- file.path(dir, paste0(base, "_offline.html"))
  # Quarto names a document's supporting-resources folder after the *source*
  # .qmd's stem, not after -o's output basename -- so both the online and
  # offline renders below write into this same folder. The offline
  # (embed-resources: true) pass inlines what it can from it and then
  # deletes it, which can leave dangling references (e.g. via the lightbox
  # extension) to images that no longer exist on disk by the time we get to
  # the fallback-inlining step. We back it up after the online render (whose
  # figures are deterministic thanks to set.seed()) and restore it before
  # inlining so those files are still there to embed.
  resource_files_dir <- file.path(dir, paste0(base, "_files"))
  resource_files_backup <- file.path(
    tempdir(),
    paste0(base, "_files_backup_", as.integer(Sys.time()))
  )

  old_wd <- setwd(dir)
  on.exit(setwd(old_wd), add = TRUE)

  message("Rendering online version...")
  system2(
    "quarto",
    c(
      "render",
      shQuote(qmd_path),
      "--to",
      "revealjs",
      "-M",
      "embed-resources:false",
      "-o",
      shQuote(basename(online_html))
    )
  )

  if (dir.exists(resource_files_dir)) {
    dir.create(resource_files_backup, recursive = TRUE, showWarnings = FALSE)
    .copyDirContents(resource_files_dir, resource_files_backup)
  }

  message("Rendering offline base (embed-resources: true)...")
  system2(
    "quarto",
    c(
      "render",
      shQuote(qmd_path),
      "--to",
      "revealjs",
      "-M",
      "embed-resources:true",
      "-o",
      shQuote(basename(offline_html))
    )
  )

  if (dir.exists(resource_files_backup)) {
    .copyDirContents(resource_files_backup, resource_files_dir)
    unlink(resource_files_backup, recursive = TRUE)
  }

  message("Inlining every remaining local/remote resource...")
  html <- offline_html |>
    readr::read_file() |>
    .inlineAllResources(base_dir = dir)
  readr::write_file(html, offline_html)

  leftover <- stringr::str_extract_all(
    html,
    paste0(base, "(_offline)?_files/[^\"'\\s]*")
  )[[1]] |>
    unique()
  if (length(leftover) > 0) {
    warning(
      "Offline HTML still references ",
      length(leftover),
      " local file(s) that could not be inlined -- it is NOT fully standalone:\n  ",
      paste(leftover, collapse = "\n  ")
    )
  }

  if (!keep_offline_files && dir.exists(resource_files_dir)) {
    unlink(resource_files_dir, recursive = TRUE)
  }

  if (!dir.exists(seafile_dir)) {
    stop("Seafile path not found: ", seafile_dir)
  }
  seafile_html <- file.path(seafile_dir, basename(offline_html))
  message("Moving offline HTML to ", seafile_dir, " ...")
  if (file.exists(seafile_html)) unlink(seafile_html)
  moved <- file.rename(offline_html, seafile_html)
  if (!moved) {
    # file.rename can fail across filesystems/drives; fall back to copy + delete
    file.copy(offline_html, seafile_html, overwrite = TRUE)
    unlink(offline_html)
  }

  .ensureGitignored(repo_root, "*_offline.html")

  invisible(list(
    online = online_html,
    offline = seafile_html,
    self_contained = length(leftover) == 0,
    published_figures = published_figures
  ))
}
