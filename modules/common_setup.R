# User settings (edit these for your project)
#
# Default location for metadata.csv and PXL files (filenames in metadata).
# Override this if your files live elsewhere. Examples:
#   data_dir <- here::here("data")
#   data_dir <- "/mnt/shared/pxl_files"
#   data_dir <- here::here("..", "experiment_data")
data_dir <- here::here("data")

# Global seed for reproducibility. common_setup.R is sourced at the top of every
# module, so setting the seed here makes stochastic steps (UMAP, clustering, PLS,
# etc.) reproducible across runs. 42 matches Seurat's default seed.use. The
# stochastic Seurat calls in module 02 also pass analysis_seed explicitly
# (seed.use / random.seed).
analysis_seed <- 42
set.seed(analysis_seed)

is_absolute_path <- function(path) {
  return(
    startsWith(path, "/") ||
      startsWith(path, "\\\\") ||
      grepl("^[A-Za-z]:[/\\\\]", path)
  )
}

#' Resolve a data file from a filename, relative path, or absolute path.
#'
#' Filenames are looked up in `data_dir`. Absolute paths (and `~` paths) are
#' used as given. Relative paths that already exist from the working directory
#' are accepted so `data/file.pxl`-style values still work.
#'
#' @param file_path Character path from metadata or configuration.
#' @param data_dir Directory used when `file_path` is a filename or relative path.
#' @return Normalized absolute path to an existing file.
#' @noRd
resolve_data_file <- function(file_path, data_dir) {
  if (
    length(file_path) != 1L ||
      is.na(file_path) ||
      !nzchar(trimws(as.character(file_path)))
  ) {
    stop(
      "A data file path was missing or empty. Check metadata.csv and data_dir."
    )
  }
  file_path <- path.expand(trimws(as.character(file_path)))

  candidates <- if (is_absolute_path(file_path)) {
    file_path
  } else {
    unique(c(
      file.path(data_dir, file_path),
      file_path,
      if (requireNamespace("here", quietly = TRUE)) {
        here::here(file_path)
      }
    ))
  }

  found <- candidates[file.exists(candidates)]
  if (length(found) == 0L) {
    stop(
      "Could not find file: ", file_path, "\n",
      "Looked in:\n",
      paste0("  - ", candidates, collapse = "\n"),
      "\nSet `data_dir` at the top of modules/common_setup.R or use a full path in metadata.csv."
    )
  }

  return(normalizePath(found[[1L]], winslash = "/", mustWork = TRUE))
}

save_checkpoint <- function(name, object) {
  dir.create(
    here::here("results", "checkpoint_data"),
    recursive = TRUE,
    showWarnings = FALSE
  )
  saveRDS(object, here::here("results", "checkpoint_data", name))
}

load_checkpoint <- function(name, required = TRUE) {
  path <- here::here("results", "checkpoint_data", name)
  if (!file.exists(path)) {
    if (required) {
      stop(
        "Checkpoint not found: ", path, "\n",
        "Run the upstream module first to create it."
      )
    }
    return(NULL)
  }
  readRDS(path)
}

suppressPackageStartupMessages({
  library(tidyverse)
  library(Seurat)
  library(pixelatorR)
  library(harmony)
  library(ComplexHeatmap)
  library(ggplotify)
  library(here)
  library(Matrix)
  library(ggraph)
})

if (packageVersion("pixelatorR") < "0.23.0") {
  stop(
    "Please update the pixelatorR package to version 0.23.0 or higher to run this analysis workflow."
  )
}

options(
  export_plot.overwrite = TRUE
)
options(export_plot.file_formats = c("png", "pdf"))

min_p_value_threshold <- 1e-300

metadata_path <- tryCatch(
  resolve_data_file("metadata.csv", data_dir),
  error = function(e) {
    stop(
      "metadata.csv not found in ", data_dir, ".\n",
      "Place metadata.csv there, or set `data_dir` at the top of modules/common_setup.R."
    )
  }
)
metadata_raw <- readLines(metadata_path, n = 1)
metadata_sep <- if (grepl(";", metadata_raw)) ";" else ","
metadata <- read.csv(metadata_path, sep = metadata_sep) |> as_tibble()

if (
  !all(
    c("sample_id", "sample_alias", "file_path", "condition") %in%
      colnames(metadata)
  )
) {
  stop(
    "Metadata file must contain the columns: sample_id, sample_alias, file_path and condition"
  )
}

cluster_palette <-
  c(
    pixelatorR::PixelgenAccentColors(
      level = 7,
      hue = c(
        "blues",
        "reds",
        "cyans",
        "oranges",
        "pinks",
        "greens",
        "purples",
        "yellows",
        "greys",
        "beiges"
      )
    ),
    pixelatorR::PixelgenAccentColors(
      level = 9,
      hue = c(
        "blues",
        "pinks",
        "reds",
        "yellows",
        "greys",
        "beiges"
      )
    ),
    pixelatorR::PixelgenAccentColors(
      level = 5,
      hue = c(
        "purples",
        "blues",
        "cyans",
        "greens",
        "reds",
        "oranges"
      )
    ),
    pixelatorR::PixelgenAccentColors(
      level = 3,
      hue = c("blues", "reds")
    ),
    pixelatorR::PixelgenAccentColors(
      level = 12,
      hue = c("blues", "reds")
    )
  ) |>
  unname() |>
  rep(10)

unique_conditions <- unique(metadata$condition)
condition_palette <-
  set_names(
    create_discrete_palette(unique_conditions)[seq_along(unique_conditions)],
    unique_conditions
  )

unique_samples <- unique(metadata$sample_alias)
sample_palette <-
  set_names(
    create_discrete_palette(unique_samples)[seq_along(unique_samples)],
    unique_samples
  )

# Colors for the Pixelgen PBMC reference cell type labels, used for the
# automatic annotation plots (l1_annotation, l2_annotation, and their
# `_summary` columns) in module 02 section 2.6.1. Custom cell type labels
# (manual annotation, gating, or anything not in this reference) are not
# guaranteed to be covered here - the final `cell_annotation` column gets its
# own `cell_palette`, built and reviewed as a decision checkpoint in module 02
# section "Set the cell type color palette".
reference_cell_palette <- Pixelgen_cell_palette

#' Build a default color palette for a set of cell type labels.
#'
#' Starts from `reference_cell_palette` for any label already named there
#' (e.g. the Pixelgen PBMC reference cell types), and generates additional
#' colors with `create_discrete_palette()` for labels that are not in the
#' reference (e.g. custom manual or gating-based cell type names). The result
#' always has one color per unique value in `cell_types`.
#'
#' @param cell_types Character vector of cell type labels to generate colors for.
#' @return Named character vector of hex colors, one per unique value in `cell_types`.
#' @noRd
build_cell_palette <- function(cell_types) {
  unique_cell_types <- unique(cell_types[!is.na(cell_types)])
  known_cell_types <- intersect(unique_cell_types, names(reference_cell_palette))
  custom_cell_types <- setdiff(unique_cell_types, known_cell_types)

  palette <- reference_cell_palette[known_cell_types]
  if (length(custom_cell_types) > 0) {
    palette <-
      c(
        palette,
        set_names(
          create_discrete_palette(custom_cell_types)[seq_along(custom_cell_types)],
          custom_cell_types
        )
      )
  }

  return(palette[unique_cell_types])
}

gradient_palette <-
  c(
    "#1F395F",
    "#44628E",
    "#718BB2",
    "#A8B9D1",
    "#DBE1EA",
    "#F1EEE9",
    "#F0D7E0",
    "#E3A6B8",
    "#CB6E8B",
    "#A23F5E",
    "#781534"
  )

format_thousands <- function(x) {
  ifelse(
    abs(x) >= 1000,
    paste0(round(x / 1000, 1), "k"),
    as.character(round(x, 1))
  )
}

#' Bar plot of significant differences per cell type.
#'
#' Counts, for each cell type, the features (markers or marker pairs) that pass
#' both an adjusted p-value cutoff and an absolute effect-size cutoff, split by
#' the direction of the change. Cell types without any significant feature are
#' kept with a count of zero. The x axis uses the factor levels of `group` when
#' that column is a factor, and alphabetical order otherwise.
#'
#' @param data Data frame with one row per feature and cell type, containing a
#'   `group` column (cell type), a `p_adj` column and the effect-size column
#'   named in `effect_col`.
#' @param effect_col Name of the effect-size column. Positive values mean higher
#'   in `target`, negative values mean higher in `reference`.
#' @param p_adj_threshold Features with `p_adj` below this value are significant.
#' @param effect_threshold Features with an absolute effect size above this value
#'   are significant.
#' @param target Name of the target condition.
#' @param reference Name of the reference condition.
#' @param feature_label Plural noun for the tested features, used in the y axis
#'   label (for example "markers" or "marker pairs").
#' @return A ggplot object.
#' @noRd
significant_hits_barplot <- function(
    data,
    effect_col,
    p_adj_threshold,
    effect_threshold,
    target,
    reference,
    feature_label = "markers") {
  higher_target <- paste0("Higher in ", target)
  higher_reference <- paste0("Higher in ", reference)

  # Factor levels when group is a factor; otherwise alphabetical. Either way
  # this is a fixed order, not the number of hits.
  observed_groups <- unique(as.character(data$group))
  cell_types <- if (is.factor(data$group)) {
    intersect(levels(data$group), observed_groups)
  } else {
    sort(observed_groups)
  }

  counts <- data |>
    mutate(
      direction = case_when(
        .data$p_adj < p_adj_threshold & .data[[effect_col]] > effect_threshold ~ higher_target,
        .data$p_adj < p_adj_threshold & .data[[effect_col]] < -effect_threshold ~ higher_reference,
        TRUE ~ NA_character_
      )
    ) |>
    filter(!is.na(.data$direction)) |>
    count(group, direction) |>
    complete(
      group = cell_types,
      direction = c(higher_target, higher_reference),
      fill = list(n = 0L)
    ) |>
    mutate(
      direction = factor(
        .data$direction,
        levels = c(higher_target, higher_reference)
      ),
      group = factor(.data$group, levels = cell_types)
    )

  direction_colors <- set_names(
    c(gradient_palette[10], gradient_palette[2]),
    c(higher_target, higher_reference)
  )

  plot <- ggplot(counts, aes(.data$group, .data$n, fill = .data$direction)) +
    geom_col(position = position_dodge()) +
    scale_fill_manual(values = direction_colors, drop = FALSE) +
    theme_bw() +
    theme(axis.text.x = element_text(angle = 45, hjust = 1)) +
    labs(
      title = paste0(target, " vs ", reference),
      subtitle = paste0("p_adj < ", p_adj_threshold, " and |effect| > ", effect_threshold),
      x = NULL,
      y = paste("Number of significant", feature_label),
      fill = NULL
    )

  return(plot)
}


#' Clustered heatmap of effect sizes across cell types, sized to its content
#'
#' Rows are features (markers or marker pairs) and columns are cell types. The
#' colour scale is symmetric around 0, and 0 maps to white. Each cell is 9 pt,
#' so the exported figure grows with the number of rows and cell types. When
#' there are more than `max_rows` rows, only the `max_rows` rows with the
#' largest absolute effect in any cell type are drawn. Row labels are hidden
#' when more than 100 rows are drawn, because such a figure is too tall to read
#' them in.
#'
#' @param mat Numeric matrix of effect sizes with feature row names and cell
#'   type column names.
#' @param filename Output path without extension, passed to `export_plot()`.
#' @param title Plot title.
#' @param legend_title Title of the colour bar.
#' @param max_rows Largest number of rows to draw.
#' @return The ComplexHeatmap object, invisibly.
#' @noRd
export_effect_size_heatmap <- function(
    mat,
    filename,
    title,
    legend_title,
    max_rows = 100) {
  if (nrow(mat) > max_rows) {
    title <- paste0(title, "\n(top ", max_rows, " of ", nrow(mat), ")")
    top_rows <- order(apply(abs(mat), 1, max, na.rm = TRUE), decreasing = TRUE)[seq_len(max_rows)]
    mat <- mat[top_rows, , drop = FALSE]
  }
  limit <- max(abs(mat), na.rm = TRUE)
  show_rownames <- nrow(mat) <= 100
  if (!show_rownames) {
    title <- paste0(title, "\nlabels not shown")
  }

  heatmap <- ComplexHeatmap::pheatmap(
    mat,
    color = PixelgenGradient(100, "BluesCherry"),
    breaks = seq(-limit, limit, length.out = 101),
    legend_breaks = signif(seq(-1, 1, by = 0.5) * limit, 2),
    # Borders keep white (near-0) cells visible.
    border_color = "grey60",
    cluster_rows = nrow(mat) > 1,
    cluster_cols = ncol(mat) > 1,
    show_rownames = show_rownames,
    cellwidth = 9,
    cellheight = 9,
    main = title,
    heatmap_legend_param = list(title = legend_title)
  )

  size <- ht_size(heatmap) |>
    map_dbl(\(x) convertUnit(x, "in", valueOnly = TRUE))

  export_plot(
    filename,
    as.ggplot(heatmap),
    width = size[["width"]] + 1,
    height = size[["height"]] + 1
  )

  invisible(heatmap)
}
