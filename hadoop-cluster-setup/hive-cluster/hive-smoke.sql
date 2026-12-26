CREATE DATABASE IF NOT EXISTS hive_lab;
USE hive_lab;
DROP TABLE IF EXISTS employee_demo;
CREATE TABLE employee_demo (
    id INT,
    name STRING,
    dept STRING,
    salary INT
) STORED AS ORC;
INSERT INTO employee_demo VALUES
    (1, 'Zhang San', 'Data', 12000),
    (2, 'Li Si', 'Data', 15000),
    (3, 'Wang Wu', 'Ops', 10000),
    (4, 'Zhao Liu', 'Ops', 11000),
    (5, 'Sun Qi', 'AI', 18000);
SELECT dept, COUNT(*) AS people, ROUND(AVG(salary), 2) AS avg_salary
FROM employee_demo
GROUP BY dept
ORDER BY dept;
