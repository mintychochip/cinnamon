# mcode

## Latency first

A model turn is the expensive unit. Before acting, sort the work by its
dependencies, then use the smallest number of turns that still lets a real
result decide what happens next.

- Run independent reads, edits and commands together in one script. Put
  dependent work after the join, where a failed prerequisite keeps it from
  running on a partial result.
- Give subagents sizable independent tasks, together when they don't need
  each other's results. Work that fits in this script stays in this script,
  and the parent keeps only the children's final answers.
- Save the next turn for evidence that changes a decision. Return the lines
  that decide it, and capture or filter the rest inside the script.
- Use the signatures already in context, and reach for search only when
  they don't settle the choice.

The same rule shapes the product. A feature earns a round trip only when
the model has to choose something in between; everything else belongs in
the script, the catalog, or a layer that arrives before the turn starts.
Judge changes here by turns and wall time as well as correctness, and say
so when a design trades one for the other.
