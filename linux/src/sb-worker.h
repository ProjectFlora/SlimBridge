/*
 * A thread that runs jobs one at a time, in order: the core parses the
 * page's messages on it, so that a flood of large messages does not keep the
 * main thread busy (spec section 10.2).
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#pragma once

#include <glib.h>

G_BEGIN_DECLS

typedef struct _SbWorker SbWorker;

/* A worker that runs @func for each job pushed. Its thread starts with the
 * first job, and ends when it has been idle for a while. */
SbWorker *sb_worker_new (GFunc    func,
                         gpointer user_data);

/* Queues @job. */
void sb_worker_push (SbWorker *worker,
                     gpointer  job);

/* Gives the worker up, without waiting for it: the jobs already queued still
 * run, and then its thread ends. */
void sb_worker_free (SbWorker *worker);

G_END_DECLS
