# Dashboard

Built in Amazon QuickSight on the `v_dash_*` views created by `sql/07_analytics.sql`. It connects as the read-only `ef_dashboard` login, which can read those views and nothing else. Setup steps: [docs/AWS_DEPLOYMENT.md](../docs/AWS_DEPLOYMENT.md).

| View | Question |
| --- | --- |
| v_dash_kpis | Headline numbers |
| v_dash_client_annual | Q1 Annual surcharge by client and year-over-year change |
| v_dash_pollutant_share | Q2 Which pollutant (BOD or TSS) drives each industry's surcharge |
| v_dash_bod_trend | Q3 Facilities whose BOD strength is trending up (rolling 3-month average) |
| v_dash_sampling_compliance | Q4 Sampling compliance by facility (months with zero samples included) |
| v_dash_lab_quality | Q5 Lab results rejected, by lab and reason |
| v_dash_lab_turnaround | Q6 Lab turnaround time (average, 90th percentile, max) |
| v_dash_statement_timeliness | Q7 Statements issued on time, late or overdue |
| v_dash_rate_change_impact | Q8 Cost of the 2025 rate increases per client |

Add dashboard screenshots to this folder once it's built.
