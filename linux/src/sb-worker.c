/*
 * The worker thread of the protocol core.
 *
 * It is a POSIX thread, not a GThread: the JSON parser recurses once per
 * nesting level, up to 512 levels, and GLib cannot set the stack size. The
 * default is 128 KiB with some C libraries, too little to rely on for text
 * that a page chooses.
 *
 * Copyright 2026 ProjectFlora
 * SPDX-License-Identifier: Apache-2.0
 */

#include "sb-worker.h"

#include <pthread.h>

/* The usual stack size of a main thread. Only the part in use takes memory. */
#define STACK_SIZE (8 * 1024 * 1024)

/* How long the thread waits for another job before it ends. */
#define IDLE_TIME (10 * G_TIME_SPAN_SECOND)

struct _SbWorker
{
  gatomicrefcount ref_count; /* the owner, and the thread while it runs */
  GFunc           func;
  gpointer        user_data;
  /* Guards the members below; the condition wakes the thread. */
  GMutex   mutex;
  GCond    cond;
  GQueue   jobs;
  gboolean running;
  gboolean closed;
};

static void
worker_unref (SbWorker *worker)
{
  if (!g_atomic_ref_count_dec (&worker->ref_count))
    return;
  g_mutex_clear (&worker->mutex);
  g_cond_clear (&worker->cond);
  g_free (worker);
}

static void *
worker_run (void *data)
{
  SbWorker *worker = data;

  g_mutex_lock (&worker->mutex);
  while (TRUE)
    {
      gint64 end = g_get_monotonic_time () + IDLE_TIME;

      while (g_queue_is_empty (&worker->jobs) && !worker->closed)
        {
          if (!g_cond_wait_until (&worker->cond, &worker->mutex, end))
            break;
        }
      if (g_queue_is_empty (&worker->jobs))
        break;
      {
        gpointer job = g_queue_pop_head (&worker->jobs);

        g_mutex_unlock (&worker->mutex);
        worker->func (job, worker->user_data);
        g_mutex_lock (&worker->mutex);
      }
    }
  worker->running = FALSE;
  g_mutex_unlock (&worker->mutex);
  worker_unref (worker);
  return NULL;
}

static void
worker_start (SbWorker *worker)
{
  pthread_attr_t attributes;
  pthread_t      thread;
  int            problem;

  g_atomic_ref_count_inc (&worker->ref_count);
  pthread_attr_init (&attributes);
  pthread_attr_setstacksize (&attributes, STACK_SIZE);
  pthread_attr_setdetachstate (&attributes, PTHREAD_CREATE_DETACHED);
  problem = pthread_create (&thread, &attributes, worker_run, worker);
  pthread_attr_destroy (&attributes);
  /* As g_thread_new() does: the app cannot go on without its threads. */
  if (problem != 0)
    g_error ("Could not create the parse thread: %s", g_strerror (problem));
}

SbWorker *
sb_worker_new (GFunc    func,
               gpointer user_data)
{
  SbWorker *worker = g_new0 (SbWorker, 1);

  g_atomic_ref_count_init (&worker->ref_count);
  worker->func = func;
  worker->user_data = user_data;
  g_mutex_init (&worker->mutex);
  g_cond_init (&worker->cond);
  g_queue_init (&worker->jobs);
  return worker;
}

void
sb_worker_push (SbWorker *worker,
                gpointer  job)
{
  g_mutex_lock (&worker->mutex);
  g_queue_push_tail (&worker->jobs, job);
  if (worker->running)
    {
      g_cond_signal (&worker->cond);
    }
  else
    {
      worker->running = TRUE;
      worker_start (worker);
    }
  g_mutex_unlock (&worker->mutex);
}

void
sb_worker_free (SbWorker *worker)
{
  g_mutex_lock (&worker->mutex);
  worker->closed = TRUE;
  g_cond_signal (&worker->cond);
  g_mutex_unlock (&worker->mutex);
  worker_unref (worker);
}
