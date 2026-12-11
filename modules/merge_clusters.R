# Cluster merging with sc-SHC (Grabski, Street and Irizarry, Nature Methods
# 2023), used in module 02 section 2.4.
#
# `merge_clusters()` is the function the module calls. The two functions
# after it are modified copies of scSHC::testClusters() and
# scSHC:::test_split() (sc-SHC 0.1.0, https://github.com/igrabski/sc-SHC,
# Artistic License 2.0). The changes are marked "CHANGED":
#
# - test_clusters_logcp10k(): the cluster tree is built on log-CP10K
#   pseudobulk profiles instead of marker proportions.
# - test_split_seeded(): every null simulation gets its own seed, and the
#   simulations run on the workers that merge_clusters() starts instead of
#   on forked processes. The result is the same for any number of cores.
#
# The rest of the copied code follows upstream. It is only restyled, with
# `|` and `1:n` replaced by `||` and `seq_*()` for the linter. Calls to
# functions that scSHC imports or keeps internal are prefixed with their
# package.

#' Merge clusters that are not statistically distinct
#'
#' Tests the clusters with sc-SHC and merges the ones the test cannot tell
#' apart. sc-SHC only tests a split in samples with more than 20 cells on
#' each side, so clusters with fewer than 21 cells in every sample are left
#' out of the test and kept as they are.
#'
#' @param counts Raw counts, with markers in rows and cells in columns.
#' @param clusters Cluster of each cell.
#' @param batch Batch of each cell, usually its sample. sc-SHC tests every
#'   split within each batch.
#' @param num_pcs Number of principal components sc-SHC uses to measure how
#'   far apart two groups of cells are.
#' @param alpha Family-wise error rate: the chance of keeping at least one
#'   split that is not real.
#' @param cores Number of cores for the simulations. With more than one, the
#'   simulations run on that many R worker processes.
#' @param seed Seed for the simulations.
#' @return A tibble with one row per cluster in `clusters`: `raw_cluster`,
#'   `merged_cluster` (numbered from 0, largest first) and `status`
#'   ("tested" or "untested").
merge_clusters <- function(
  counts,
  clusters,
  batch,
  num_pcs = 15,
  alpha = 0.05,
  cores = 2,
  seed = 42
) {
  clusters <- factor(clusters)
  cluster_ids <- as.character(clusters)
  batch <- as.character(batch)

  if (cores > 1) {
    workers <- parallel::makeCluster(cores)
    on.exit(
      {
        parallel::stopCluster(workers)
        parallel::setDefaultCluster(NULL)
      },
      add = TRUE
    )
    # The workers need the same package library as this session.
    parallel::clusterCall(workers, .libPaths, .libPaths())
    parallel::setDefaultCluster(workers)
  }

  largest_sample_count <- apply(table(cluster_ids, batch), 1, max)
  testable_clusters <- names(which(largest_sample_count >= 21))
  is_testable <- cluster_ids %in% testable_clusters

  merged <- paste0("untested_", cluster_ids)
  merged[is_testable] <- cluster_ids[is_testable]
  if (length(testable_clusters) > 1) {
    set.seed(seed)
    merged[is_testable] <- test_clusters_logcp10k(
      counts[, is_testable],
      cluster_ids[is_testable],
      batch = batch[is_testable],
      var.genes = rownames(counts),
      num_PCs = num_pcs,
      alpha = alpha,
      cores = cores
    )[[1]]
  }

  merged_by_size <- names(sort(table(merged), decreasing = TRUE))
  tibble::tibble(
    raw_cluster = clusters,
    merged_cluster = factor(
      match(merged, merged_by_size) - 1,
      levels = seq_along(merged_by_size) - 1
    ),
    status = ifelse(is_testable, "tested", "untested")
  ) |>
    dplyr::distinct() |>
    dplyr::arrange(merged_cluster, raw_cluster)
}

#' Run one sc-SHC null simulation with its own seed
#'
#' @param seed Seed for this simulation.
#' @param ... Arguments passed to `scSHC:::generate_null_statistic()`.
#' @return The test statistic of the simulated data.
simulate_null_statistic <- function(seed, ...) {
  set.seed(seed)
  scSHC:::generate_null_statistic(...)
}

#' Run the null simulations on one core or on the workers
#'
#' @param seeds One seed per simulation.
#' @param cores Number of cores. With more than one, the simulations run on
#'   the workers that `merge_clusters()` registered.
#' @param ... Arguments passed to `simulate_null_statistic()`.
#' @return A list with one test statistic per seed.
simulate_null_statistics <- function(seeds, cores, ...) {
  if (cores > 1) {
    parallel::parLapply(NULL, seeds, simulate_null_statistic, ...)
  } else {
    lapply(seeds, simulate_null_statistic, ...)
  }
}

test_clusters_logcp10k <- function(
  data,
  cluster_ids,
  batch = NULL,
  var.genes = NULL,
  alpha = 0.05,
  num_features = 2500,
  num_PCs = 30,
  parallel = TRUE,
  cores = 2
) {
  if (is.null(var.genes)) {
    dev <- scry::devianceFeatureSelection(data)
    var.genes <- rownames(data)[order(dev, decreasing = TRUE)[1:num_features]]
  } else {
    var.genes <- intersect(var.genes, rownames(data))
  }
  if (is.null(batch)) {
    batch <- rep("1", ncol(data))
  }
  if (is.factor(batch) || is.numeric(batch)) {
    warning("Converting batch vector to character")
    batch <- as.character(batch)
  }
  names(batch) <- colnames(data)
  if (is.factor(cluster_ids) || is.numeric(cluster_ids)) {
    warning("Converting cluster labels to character")
    cluster_ids <- as.character(cluster_ids)
  }
  if (is.null(colnames(data))) {
    warning("Assigning cell names automatically to the columns")
    colnames(data) <- paste0("cell", seq_len(ncol(data)))
  }

  # Create hierarchy of clusters
  pseudobulk <- aggregate(
    t(as.matrix(data[var.genes, ])),
    by = list(cluster_ids),
    sum
  )
  rownames(pseudobulk) <- pseudobulk[, 1]
  pseudobulk <- pseudobulk[, 2:ncol(pseudobulk)]
  # CHANGED: log-transform the proportions (log1p of counts per 10,000)
  # before computing distances between clusters.
  pseudobulk <- log1p(sweep(pseudobulk, 1, rowSums(pseudobulk), "/") * 1e4)
  pseudobulk.d <- dist(pseudobulk)
  pseudobulk.hc <- hclust(pseudobulk.d, method = "ward.D")
  dend <- as.dendrogram(pseudobulk.hc)

  # Traverse the tree and store clusters and q-FWERs
  dends_to_test <- list(dend)
  clusters <- list()
  node0 <- NULL
  counter <- 0
  parents <- list("root")

  while (length(dends_to_test) > 0) {
    # Identify the two-way split
    cuts <- dendextend::cutree(
      dends_to_test[[1]],
      k = 2,
      order_clusters_as_data = FALSE
    )
    leaves <- dendextend::get_leaves_attr(dends_to_test[[1]], "label")
    ids1 <- which(cluster_ids %in% leaves[cuts == 1])
    ids2 <- which(cluster_ids %in% leaves[cuts == 2])
    alpha_level <- alpha *
      ((sum(cluster_ids %in% leaves) - 1) / (ncol(data) - 1))

    # Remove any cells from batches with poor representation
    tab <- table(
      batch[c(ids1, ids2)],
      c(rep(1, length(ids1)), rep(2, length(ids2)))
    )
    to.keep <- rownames(tab)[which(matrixStats::rowMins(tab) > 20)]
    ids1 <- ids1[batch[ids1] %in% to.keep]
    ids2 <- ids2[batch[ids2] %in% to.keep]

    # Get p-value of the split
    if (length(to.keep) > 0) {
      test <- test_split_seeded(
        data,
        ids1,
        ids2,
        var.genes,
        num_PCs,
        batch,
        alpha_level,
        cores,
        posthoc = TRUE
      )
    } else {
      test <- 1
    }

    # Compare to significance threshold
    if (test < alpha_level) {
      # If significant: get left and right branches
      left <- dends_to_test[[1]][[1]]
      right <- dends_to_test[[1]][[2]]

      # Compute q-FWER
      if (is.null(node0)) {
        node0 <- data.tree::Node$new(paste0(
          "Node 0: ",
          min(
            round(
              test * (ncol(data) - 1) / (sum(cluster_ids %in% leaves) - 1),
              2
            ),
            1
          )
        ))
      } else {
        do.call(
          "<-",
          list(
            paste0("node", counter),
            eval(parse(text = parents[[1]]))$AddChild(paste0(
              "Node ",
              counter,
              ": ",
              min(
                round(
                  test * (ncol(data) - 1) / (sum(cluster_ids %in% leaves) - 1),
                  2
                ),
                1
              )
            ))
          )
        )
      }

      # If there are no further splits down a branch, make it a cluster
      # Otherwise, add it to the stack
      if (
        suppressWarnings(max(dendextend::get_branches_heights(left))) != (-Inf)
      ) {
        dends_to_test[[length(dends_to_test) + 1]] <- left
        parents[[length(parents) + 1]] <- paste0("node", counter)
      } else {
        clusters[[length(clusters) + 1]] <- dendextend::get_leaves_attr(
          left,
          "label"
        )
        do.call(
          "<-",
          list(
            paste0("Cluster", length(clusters)),
            eval(parse(text = paste0("node", counter)))$AddChild(paste0(
              "Cluster ",
              length(clusters)
            ))
          )
        )
      }
      if (
        suppressWarnings(max(dendextend::get_branches_heights(right))) != (-Inf)
      ) {
        dends_to_test[[length(dends_to_test) + 1]] <- right
        parents[[length(parents) + 1]] <- paste0("node", counter)
      } else {
        clusters[[length(clusters) + 1]] <- dendextend::get_leaves_attr(
          right,
          "label"
        )
        do.call(
          "<-",
          list(
            paste0("Cluster", length(clusters)),
            eval(parse(text = paste0("node", counter)))$AddChild(paste0(
              "Cluster ",
              length(clusters)
            ))
          )
        )
      }

      counter <- counter + 1
    } else {
      # If not significant: create cluster
      clusters[[length(clusters) + 1]] <- leaves

      # Compute q-FWER
      if (is.null(node0)) {
        node0 <- data.tree::Node$new(paste0(
          "Cluster 0: ",
          min(
            round(
              test * (ncol(data) - 1) / (sum(cluster_ids %in% leaves) - 1),
              2
            ),
            1
          )
        ))
      } else {
        do.call(
          "<-",
          list(
            paste0("Cluster", length(clusters)),
            eval(parse(text = parents[[1]]))$AddChild(paste0(
              "Cluster ",
              length(clusters),
              ": ",
              min(
                round(
                  test * (ncol(data) - 1) / (sum(cluster_ids %in% leaves) - 1),
                  2
                ),
                1
              )
            ))
          )
        )
      }
    }
    dends_to_test[[1]] <- NULL
    parents[[1]] <- NULL
  }

  # Return vector of new, merged cluster labels
  cluster_labels <- cluster_ids
  for (x in seq_along(clusters)) {
    cluster_labels[which(cluster_ids %in% clusters[[x]])] <- paste0("new", x)
  }
  return(list(cluster_labels, node0))
}

test_split_seeded <- function(
  data,
  ids1,
  ids2,
  var.genes,
  num_PCs,
  batch,
  alpha_level,
  cores,
  posthoc
) {
  # Re-order data
  cell1s <- data[, ids1]
  cell2s <- data[, ids2]
  true <- cbind(cell1s, cell2s)
  batch <- batch[c(ids1, ids2)]

  # Re-run dimension reduction and calculate test statistic
  gm <- scSHC:::reduce_dimension(true[var.genes, ], batch, num_PCs)
  gm_sub.x <- gm[[2]]
  labs <- c(rep(1, length(ids1)), rep(2, length(ids2)))
  Qclust <- sapply(unique(batch), function(b) {
    scSHC:::ward_linkage(gm_sub.x[batch == b, ], labs[batch == b])
  })
  names(Qclust) <- unique(batch)
  stat <- median(Qclust)

  # Determine the set of "on" genes
  phi_stat <- scSHC:::poisson_dispersion_stats(true[var.genes, ])
  check_means <- matrixStats::rowMins(sapply(unique(batch), function(b) {
    Matrix::rowSums(true[var.genes, batch == b])
  }))
  on_genes <- which(
    pnorm(phi_stat, lower.tail = FALSE) < 0.05 & check_means != 0
  )

  # Fit model
  params <- scSHC:::fit_model(true[var.genes, ], on_genes, batch, num_PCs)

  # CHANGED: every null simulation gets its own seed, drawn here, so the
  # result does not depend on the number of cores.
  null_seeds <- sample.int(.Machine$integer.max, 51)
  on.exit(set.seed(null_seeds[51]))

  # Generate null distribution of test statistics
  # CHANGED: simulate_null_statistics() replaces mclapply().
  Qclusts2_1 <- simulate_null_statistics(
    null_seeds[1:10],
    cores,
    true[var.genes, ],
    params,
    on_genes,
    batch,
    num_PCs,
    gm,
    labs,
    posthoc
  )

  # Quit early if p-value is much smaller or much larger than alpha level
  Qclusts2 <- unlist(Qclusts2_1)
  fit <- MASS::fitdistr(Qclusts2, "normal")
  pval <- 1 - pnorm(stat, mean = fit$estimate[1], sd = fit$estimate[2])
  if (pval < 0.1 * alpha_level || pval > 10 * alpha_level) {
    return(pval)
  }

  # Otherwise, keep going
  # CHANGED: simulate_null_statistics() replaces mclapply().
  Qclusts2_2 <- simulate_null_statistics(
    null_seeds[11:50],
    cores,
    true[var.genes, ],
    params,
    on_genes,
    batch,
    num_PCs,
    gm,
    labs,
    posthoc
  )

  # Compute smoothed p-value
  Qclusts2 <- c(Qclusts2, unlist(Qclusts2_2))
  fit <- MASS::fitdistr(Qclusts2, "normal")
  return(1 - pnorm(stat, mean = fit$estimate[1], sd = fit$estimate[2]))
}
