E-Commerce ADBMS Project

A MySQL database for an online shop, built in stages for the Advanced Databases (ICS 2404) course. It stores users, addresses, categories, products, warehouse stock, orders, order lines and payments. It also covers query optimisation, safe concurrent checkouts, and recovery.

Requirements
MySQL 8.0 or newer (tested setup: MySQL 8.4, InnoDB)
Python 3.10+
mysql-connector-python (installed from requirements.txt)
Setup

Run these in PowerShell from the project root (the folder containing sql/ and app/):

powershell
pip install -r requirements.txt
$env:DB_PASSWORD = "your-mysql-password"

Never commit your password. The app reads it from the environment.

Optional settings (defaults in brackets): DB_HOST [127.0.0.1], DB_PORT [3306], DB_USER [root], DB_NAME [ecommerce_adbms].

Build the database
powershell
mysql -u root -p --local-infile=0

Then, inside the MySQL prompt:

sql
tee results/run_all_output.txt
source sql/run_all.sql

This drops and rebuilds the ecommerce_adbms database from scratch, so it is safe to rerun. Use source inside the MySQL prompt. In PowerShell, mysql < file.sql does not work.

Check it worked:

sql
USE ecommerce_adbms;
SHOW TABLES;
Project structure
Path	What it contains
sql/01-02	Schema, seed data, basic queries
sql/03-05	Advanced queries, views, stored procedures, triggers
sql/06	Normalisation (BCNF migration)
sql/07-10	Bulk data, EXPLAIN plans, indexes, query rewrites
sql/11-13	Transactions, concurrency demos, recovery
app/	Python CLI, benchmark and stress-test scripts
docs/	ER/EER diagrams and recovery runbook
reports/	Report for each block
results/	Saved script and benchmark output
Using the app
powershell
python app/cli.py products --limit 10
python app/cli.py orders --user 1
python app/cli.py place-order --user 1 --address 1 --product 2 --qty 1 --warehouse WH-NBO-01 --method card
python app/cli.py stock --health LOW_STOCK
python app/cli.py report
Performance benchmark (before/after indexes)

Do not use run_all.sql for this. Use the two-step process:

text
mysql> source sql/run_step1_until_baseline.sql
python app/benchmark.py --phase before
mysql> source sql/run_step2_after_baseline.sql
python app/benchmark.py --phase after
python app/benchmark.py --compare

The comparison is saved to results/benchmark_comparison.md.

Concurrency tests
powershell
python app/stress_test.py --mode oversell --threads 40 --stock 10
python app/stress_test.py --mode deadlock --threads 8 --iterations 40

The first checks that stock is never oversold under many simultaneous orders. The second checks that deadlocks are detected and retried. Manual two-session demos are in sql/12_concurrency_demos.sql. Recovery steps are in docs/recovery_runbook.md.

Troubleshooting
mysql not recognised: add C:\Program Files\MySQL\MySQL Server 8.4\bin to your PATH, then reopen PowerShell.
requirements.txt not found: you are in the wrong folder. cd into the one that contains sql/ and app/.
Script stops with an error: run_all.sql halts at the first error. Fix it and rerun; the rebuild is repeatable.
